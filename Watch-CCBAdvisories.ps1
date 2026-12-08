#Requires -Version 7.0
<#
.SYNOPSIS
    Monitors recent CCB advisories for keywords and exports CSV or sends alerts.
.DESCRIPTION
    Default: write matching advisories to a CSV report; no email is sent.
    -SendEmail: send one message per newly matched advisory through an approved SMTP relay.
    Only successfully emailed advisory URLs are recorded in the email state file.
    Matches advisory titles from the listing page; does not search full advisory bodies.
.EXAMPLE
    .\Watch-CCBAdvisories.ps1
.EXAMPLE
    .\Watch-CCBAdvisories.ps1 -Keywords HTTP,n8n,VMware -DaysBack 14 -OutputDirectory C:\Reports
.EXAMPLE
    .\Watch-CCBAdvisories.ps1 -SendEmail -SmtpServer smtp.domain.com -FromEmail alerts@domain.com -ToEmail alain.seys@outlook.com
#>
[CmdletBinding()]
param(
    [string]$AdvisoriesUrl = 'https://ccb.belgium.be/advisories',
    [ValidateNotNullOrEmpty()][string[]]$Keywords = @('HTTP','n8n'),
    [ValidateRange(1,365)][int]$DaysBack = 7,
    [switch]$SendEmail,
    [string]$SmtpServer,
    [ValidateRange(1,65535)][int]$SmtpPort = 25,
    [string]$FromEmail,
    [string]$ToEmail,
    [string]$OutputDirectory = (Join-Path $HOME 'CCBReports'),
    [string]$StateFile,
    [ValidateRange(5,120)][int]$TimeoutSec = 30
)

$ErrorActionPreference = 'Stop'
$cutoff = (Get-Date).Date.AddDays(-$DaysBack)
$baseUri = [uri]$AdvisoriesUrl
if ($baseUri.Scheme -ne 'https') { throw 'AdvisoriesUrl must use HTTPS.' }
if ($SendEmail -and ([string]::IsNullOrWhiteSpace($SmtpServer) -or
    [string]::IsNullOrWhiteSpace($FromEmail) -or [string]::IsNullOrWhiteSpace($ToEmail))) {
    throw 'Email mode requires -SmtpServer, -FromEmail, and -ToEmail.'
}
if (-not (Test-Path -LiteralPath $OutputDirectory -PathType Container)) {
    New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
}
if (-not $StateFile) { $StateFile = Join-Path $OutputDirectory 'ccb_emailed_links.txt' }

function ConvertTo-PlainText {
    param([string]$Text)
    $textOnly = [regex]::Replace($Text, '<[^>]+>', ' ')
    $textOnly = [System.Net.WebUtility]::HtmlDecode($textOnly)
    return ([regex]::Replace($textOnly, '\s+', ' ')).Trim()
}

function Get-CCBAdvisories {
    param([string]$Url, [int]$Timeout)
    Write-Host "Fetching $Url" -ForegroundColor Cyan
    $response = Invoke-WebRequest -Uri $Url -TimeoutSec $Timeout -ErrorAction Stop
    $html = [string]$response.Content
    # On the CCB listing, each advisory card contains Published: dd/MM/yyyy,
    # followed by a heading with a link to /advisories/<slug>.
    # Limit matching to one card to avoid pairing a date with a later article.
    $pattern = '(?is)Published\s*:\s*(?<date>\d{2}/\d{2}/\d{4})(?:(?!Published\s*:).){0,3500}?<a\b[^>]*href\s*=\s*["''](?<url>[^"'']+)["''][^>]*>(?<title>.*?)</a>'
    $matches = [regex]::Matches($html, $pattern)
    $found = [System.Collections.Generic.List[object]]::new()
    foreach ($match in $matches) {
        $date = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($match.Groups['date'].Value, 'dd/MM/yyyy',
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None, [ref]$date)) { continue }
        $href = [System.Net.WebUtility]::HtmlDecode($match.Groups['url'].Value)
        $absolute = [uri]::new($baseUri, $href)
        if ($absolute.Host -ne $baseUri.Host -or $absolute.AbsolutePath -notmatch '^/advisories/[^/]+') { continue }
        $title = ConvertTo-PlainText $match.Groups['title'].Value
        if (-not $title) { continue }
        $found.Add([pscustomobject]@{ PublishedDate=$date.Date; Title=$title; Link=$absolute.AbsoluteUri })
    }
    if ($found.Count -eq 0) {
        throw 'No advisory entries were parsed. The CCB page structure may have changed; no report or email was generated.'
    }
    return @($found | Sort-Object Link -Unique)
}

function Send-RelayEmail {
    param([psobject]$Advisory)
    # SMTP relay only: no implicit credentials or TLS bypass.
    $client = [System.Net.Mail.SmtpClient]::new($SmtpServer, $SmtpPort)
    $message = [System.Net.Mail.MailMessage]::new()
    try {
        $client.UseDefaultCredentials = $false
        $client.DeliveryMethod = [System.Net.Mail.SmtpDeliveryMethod]::Network
        $message.From = [System.Net.Mail.MailAddress]::new($FromEmail)
        foreach ($address in ($ToEmail -split '[;,]')) {
            if ($address.Trim()) { $message.To.Add($address.Trim()) }
        }
        $message.Subject = "CCB Advisory: $($Advisory.MatchedKeywords)"
        $message.Body = @"
A new CCB advisory matched your monitoring keywords.

Title: $($Advisory.Title)
Published: $($Advisory.PublishedDate)
Matched keywords: $($Advisory.MatchedKeywords)
Link: $($Advisory.Link)

Source: $AdvisoriesUrl
"@
        $client.Send($message)
    }
    finally { $message.Dispose(); $client.Dispose() }
}

try {
    $advisories = @(Get-CCBAdvisories -Url $AdvisoriesUrl -Timeout $TimeoutSec)
    $results = @(
        foreach ($advisory in $advisories) {
            if ($advisory.PublishedDate -lt $cutoff -or $advisory.PublishedDate -gt (Get-Date).Date) { continue }
            $matched = @($Keywords | Where-Object {
                $advisory.Title.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -ge 0
            } | Select-Object -Unique)
            if ($matched.Count -eq 0) { continue }
            [pscustomobject]@{
                PublishedDate = $advisory.PublishedDate.ToString('yyyy-MM-dd')
                Title = $advisory.Title
                MatchedKeywords = ($matched -join ', ')
                Link = $advisory.Link
            }
        }
    )
    Write-Host "Parsed $($advisories.Count) advisories; $($results.Count) recent keyword matches." -ForegroundColor Cyan

    if (-not $SendEmail) {
        $reportPath = Join-Path $OutputDirectory ("CCB_Advisories_{0}.csv" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
        # Always generate a CSV, including an empty result set with headers.
        if ($results.Count -gt 0) {
            $results | Export-Csv -LiteralPath $reportPath -NoTypeInformation -Encoding utf8
        } else {
            '"PublishedDate","Title","MatchedKeywords","Link"' | Set-Content -LiteralPath $reportPath -Encoding utf8
        }
        $results | Format-Table PublishedDate,MatchedKeywords,Title -AutoSize | Out-Host
        Write-Host "CSV report saved: $reportPath" -ForegroundColor Green
    }
    else {
        $sent = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        if (Test-Path -LiteralPath $StateFile -PathType Leaf) {
            foreach ($line in (Get-Content -LiteralPath $StateFile)) {
                if ($line.Trim()) { [void]$sent.Add($line.Trim()) }
            }
        }
        $success = 0; $failures = 0; $skipped = 0
        foreach ($item in $results) {
            if ($sent.Contains($item.Link)) { $skipped++; continue }
            try {
                Send-RelayEmail -Advisory $item
                # Persist after each successful send so a later failure cannot lose state.
                Add-Content -LiteralPath $StateFile -Value $item.Link -Encoding utf8
                [void]$sent.Add($item.Link)
                $success++
                Write-Host "Email sent: $($item.Title)" -ForegroundColor Green
            }
            catch {
                $failures++
                Write-Warning "Email failed for '$($item.Title)': $($_.Exception.Message)"
            }
        }
        Write-Host "Email summary: sent=$success, previously sent=$skipped, failed=$failures" -ForegroundColor Cyan
        if ($failures -gt 0) { throw "$failures email alert(s) failed. Failed links were not marked as sent." }
    }
}
catch {
    Write-Error "CCB monitoring failed: $($_.Exception.Message)"
    exit 1
}
