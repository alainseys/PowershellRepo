#Requires -Version 7.0
<#
.SYNOPSIS
  Audits HTTP-to-HTTPS redirects, HTTPS certificates, SPF and DMARC for domains.
.DESCRIPTION
  Read-only checks. Generates timestamped HTML and CSV reports.
  Input CSV needs a Domain column, or use -Domains directly.
  SPF/DMARC checks are syntax/policy checks, not full RFC evaluation or email deliverability tests.
  HTTP checks follow redirects manually and require the final URL to use HTTPS.
.EXAMPLE
  .\Test-WebsiteSecurity.ps1 -Domains example.com,www.example.com
.EXAMPLE
  .\Test-WebsiteSecurity.ps1 -CsvPath C:\Scripts\domains.csv -OutputDirectory C:\Reports
.EXAMPLE
  .\Test-WebsiteSecurity.ps1 -TxtPath C:\Scripts\websites.txt -OutputDirectory C:\Reports
#>
[CmdletBinding(DefaultParameterSetName='Domains')]
param(
  [Parameter(Mandatory,ParameterSetName='Domains')][string[]]$Domains,
  [Parameter(Mandatory,ParameterSetName='CSV')][string]$CsvPath,
  [Parameter(Mandatory,ParameterSetName='TXT')][string]$TxtPath,
  [string]$OutputDirectory = 'C:\Scripts\Reports',
  [ValidateRange(2,60)][int]$TimeoutSeconds = 10,
  [ValidateRange(1,15)][int]$MaxRedirects = 8,
  [ValidateRange(1,180)][int]$CertificateWarningDays = 30
)
$ErrorActionPreference = 'Stop'

function Get-TxtRecords {
  param([string]$Name)
  try {
    $answers = @(Resolve-DnsName -Name $Name -Type TXT -ErrorAction Stop)
    return @($answers | Where-Object Type -eq 'TXT' | ForEach-Object {
      # DNS TXT records may contain multiple strings: concatenate chunks of one record.
      (@($_.Strings) -join '')
    })
  } catch {
    return @()
  }
}
function Test-Spf {
  param([string]$Domain)
  $records = @(Get-TxtRecords $Domain | Where-Object { $_ -match '^v=spf1(?:\s|$)' })
  if ($records.Count -eq 0) { return @{Status='FAIL'; Record=''; Detail='No SPF record found'} }
  if ($records.Count -gt 1) { return @{Status='FAIL'; Record=($records -join ' | '); Detail='Multiple SPF records found'} }
  $record = $records[0]
  $terms = @($record -split '\s+' | Select-Object -Skip 1)
  $all = @($terms | Where-Object { $_ -match '^[+?~-]?all$' })
  $lookupTerms = @($terms | Where-Object { $_ -match '^[+?~-]?(include:|a(?::|/|$)|mx(?::|/|$)|ptr(?::|$)|exists:|redirect=)' })
  $issues = @()
  if ($all.Count -eq 0 -and -not ($terms -match '^redirect=')) { $issues += 'Missing all or redirect mechanism' }
  if ($all.Count -gt 1) { $issues += 'Multiple all mechanisms' }
  if ($lookupTerms.Count -gt 10) { $issues += 'More than 10 DNS-lookup mechanisms (static count)' }
  if ($terms -match '^[+?~-]?ptr(?::|$)') { $issues += 'Deprecated ptr mechanism' }
  $status = if ($issues.Count) { 'WARN' } else { 'PASS' }
  return @{Status=$status; Record=$record; Detail= $(if ($issues.Count) { $issues -join '; ' } else { 'Basic SPF syntax checks passed; nested DNS lookup budget not evaluated' })}
}
function Test-Dmarc {
  param([string]$Domain)
  $records = @(Get-TxtRecords "_dmarc.$Domain" | Where-Object { $_ -match '^v=DMARC1(?:\s*;|\s*$)' })
  if ($records.Count -eq 0) { return @{Status='FAIL'; Record=''; Detail='No DMARC record found'} }
  if ($records.Count -gt 1) { return @{Status='FAIL'; Record=($records -join ' | '); Detail='Multiple DMARC records found'} }
  $record = $records[0]
  $tags = @{}
  $issues = @()
  foreach ($piece in ($record -split ';')) {
    $p = $piece.Trim()
    if (-not $p) { continue }
    if ($p -notmatch '^([a-zA-Z]+)\s*=\s*(.*)$') { $issues += "Malformed tag: $p"; continue }
    $key = $Matches[1].ToLowerInvariant()
    if ($tags.ContainsKey($key)) { $issues += "Duplicate tag: $key" }
    $tags[$key] = $Matches[2].Trim()
  }
  if (-not $tags.ContainsKey('v') -or $tags['v'] -cne 'DMARC1') { $issues += 'Invalid version' }
  if (-not $tags.ContainsKey('p') -or $tags['p'] -notin @('none','quarantine','reject')) { $issues += 'Missing or invalid p policy' }
  if ($tags.ContainsKey('pct') -and ($tags['pct'] -notmatch '^\d{1,3}$' -or [int]$tags['pct'] -gt 100)) { $issues += 'Invalid pct' }
  if ($issues.Count) { return @{Status='FAIL'; Record=$record; Detail=($issues -join '; ')} }
  $status = if ($tags['p'] -eq 'none') { 'WARN' } else { 'PASS' }
  return @{Status=$status; Record=$record; Detail="Policy: $($tags['p']); basic syntax valid"}
}
function Test-HttpRedirect {
  param([string]$Domain)
  $url = "http://$Domain/"
  $hops = 0
  $visited = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $handler = [System.Net.Http.HttpClientHandler]::new()
  $handler.AllowAutoRedirect = $false
  $client = [System.Net.Http.HttpClient]::new($handler)
  $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
  try {
    while ($true) {
      if (-not $visited.Add($url)) { return @{Status='FAIL'; Detail='Redirect loop'; FinalUrl=$url} }
      $uri = [uri]$url
      if ($uri.Scheme -eq 'https') { return @{Status='PASS'; Detail="Redirected to HTTPS in $hops hop(s)"; FinalUrl=$url} }
      if ($uri.Scheme -ne 'http') { return @{Status='FAIL'; Detail='Redirected to unsupported scheme'; FinalUrl=$url} }
      $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get,$uri)
      try {
        $response = $client.Send($request,[System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)
        try {
          $code = [int]$response.StatusCode
          if ($code -in @(301,302,303,307,308)) {
            if (-not $response.Headers.Location) { return @{Status='FAIL'; Detail="HTTP $code without Location"; FinalUrl=$url} }
            if ($hops -ge $MaxRedirects) { return @{Status='FAIL'; Detail='Too many redirects'; FinalUrl=$url} }
            $url = ([uri]::new($uri,$response.Headers.Location)).AbsoluteUri
            $hops++
            continue
          }
          return @{Status='FAIL'; Detail="HTTP $code served without HTTPS redirect"; FinalUrl=$url}
        } finally { $response.Dispose() }
      } finally { $request.Dispose() }
    }
  } catch {
    return @{Status='WARN'; Detail="HTTP unavailable or request failed: $($_.Exception.Message)"; FinalUrl=$url}
  } finally { $client.Dispose(); $handler.Dispose() }
}
function Test-HttpsCertificate {
  param([string]$Domain,[int]$WarningDays)
  $captured = $null
  $sslErrors = [System.Net.Security.SslPolicyErrors]::None
  $chainDetails = ''
  $handler = [System.Net.Http.HttpClientHandler]::new()
  $handler.AllowAutoRedirect = $false
  $handler.ServerCertificateCustomValidationCallback = {
    param($message,$certificate,$chain,$errors)
    $script:captured = if ($certificate) { [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($certificate) } else { $null }
    $script:sslErrors = $errors
    $script:chainDetails = if ($chain) { (@($chain.ChainStatus | ForEach-Object StatusInformation) -join '; ').Trim() } else { '' }
    return $true # Only to collect diagnostics. Never treat this as a trusted certificate.
  }
  $script:captured = $null
  $script:sslErrors = [System.Net.Security.SslPolicyErrors]::None
  $script:chainDetails = ''
  $client = [System.Net.Http.HttpClient]::new($handler)
  $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
  try {
    $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get,"https://$Domain/")
    try {
      $response = $client.Send($request,[System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)
      $response.Dispose()
    } finally { $request.Dispose() }
    if (-not $script:captured) { return @{Status='FAIL'; Detail='No TLS certificate received'; Expiry=''; Issuer=''} }
    $cert = $script:captured
    $days = [math]::Floor(($cert.NotAfter.ToUniversalTime() - (Get-Date).ToUniversalTime()).TotalDays)
    $problems = @()
    if ($script:sslErrors -ne [System.Net.Security.SslPolicyErrors]::None) { $problems += "TLS validation: $script:sslErrors $script:chainDetails" }
    if ($days -lt 0) { $problems += 'Certificate expired' }
    if ((Get-Date) -lt $cert.NotBefore) { $problems += 'Certificate not yet valid' }
    $status = if ($problems.Count) { 'FAIL' } elseif ($days -le $WarningDays) { 'WARN' } else { 'PASS' }
    $detail = if ($problems.Count) { $problems -join '; ' } else { "Certificate valid; $days days remaining" }
    return @{Status=$status; Detail=$detail; Expiry=$cert.NotAfter.ToString('yyyy-MM-dd'); Issuer=$cert.Issuer}
  } catch {
    return @{Status='FAIL'; Detail="HTTPS/TLS connection failed: $($_.Exception.Message)"; Expiry=''; Issuer=''}
  } finally {
    $client.Dispose(); $handler.Dispose()
    if ($script:captured) { $script:captured.Dispose() }
  }
}
function Encode-Html([object]$Value) { return [System.Net.WebUtility]::HtmlEncode([string]$Value) }

if ($PSCmdlet.ParameterSetName -eq 'CSV') {
  if (-not (Test-Path -LiteralPath $CsvPath -PathType Leaf)) { throw "CSV not found: $CsvPath" }
  $rows = @(Import-Csv -LiteralPath $CsvPath)
  if ($rows.Count -eq 0 -or 'Domain' -notin $rows[0].PSObject.Properties.Name) { throw 'CSV must contain a Domain column and at least one row.' }
  $Domains = @($rows | ForEach-Object Domain)
}
if ($PSCmdlet.ParameterSetName -eq 'TXT') {
  if (-not (Test-Path -LiteralPath $TxtPath -PathType Leaf)) { throw "TXT file not found: $TxtPath" }
  $Domains = @(Get-Content -LiteralPath $TxtPath | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
}
$domainsToTest = @($Domains | ForEach-Object {
  $value = $_.Trim().ToLowerInvariant().TrimEnd('.')
  if ($value -match '^https?://') { ([uri]$value).Host } else { $value }
} | Where-Object { $_ } | Sort-Object -Unique)
if ($domainsToTest.Count -eq 0) { throw 'No domains provided.' }
foreach ($domain in $domainsToTest) {
  if ($domain -notmatch '^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$') { throw "Invalid domain: $domain" }
}
if (-not (Test-Path -LiteralPath $OutputDirectory -PathType Container)) {
  New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
}
$results = @(
  foreach ($domain in $domainsToTest) {
    Write-Host "Checking $domain ..." -ForegroundColor Cyan
    $http = Test-HttpRedirect $domain
    $tls = Test-HttpsCertificate $domain $CertificateWarningDays
    $spf = Test-Spf $domain
    $dmarc = Test-Dmarc $domain
    [pscustomobject]@{
      Domain=$domain
      HTTPStatus=$http.Status; HTTPDetail=$http.Detail; HTTPFinalUrl=$http.FinalUrl
      HTTPSStatus=$tls.Status; HTTPSDetail=$tls.Detail; CertificateExpiry=$tls.Expiry; CertificateIssuer=$tls.Issuer
      SPFStatus=$spf.Status; SPFDetail=$spf.Detail; SPFRecord=$spf.Record
      DMARCStatus=$dmarc.Status; DMARCDetail=$dmarc.Detail; DMARCRecord=$dmarc.Record
    }
  }
)
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$csvOut = Join-Path $OutputDirectory "WebsiteSecurity_$stamp.csv"
$htmlOut = Join-Path $OutputDirectory "WebsiteSecurity_$stamp.html"
$results | Export-Csv -LiteralPath $csvOut -NoTypeInformation -Encoding utf8
$headings = @('Domain','HTTP','HTTPS certificate','SPF','DMARC')
$rowsHtml = foreach ($r in $results) {
  $cells = @("<td><strong>$(Encode-Html $r.Domain)</strong></td>")
  foreach ($item in @(@($r.HTTPStatus,$r.HTTPDetail),@($r.HTTPSStatus,"$($r.HTTPSDetail) | Expires: $($r.CertificateExpiry)"),@($r.SPFStatus,"$($r.SPFDetail) | $($r.SPFRecord)"),@($r.DMARCStatus,"$($r.DMARCDetail) | $($r.DMARCRecord)"))) {
    $status = $item[0]
    $cells += "<td><span class='badge $status'>$(Encode-Html $status)</span><div class='detail'>$(Encode-Html $item[1])</div></td>"
  }
  '<tr>' + ($cells -join '') + '</tr>'
}
$counts = @{}
foreach ($category in @('HTTP','HTTPS','SPF','DMARC')) {
  foreach ($status in @('PASS','WARN','FAIL')) {
    $counts["$category$status"] = @($results | Where-Object { $_."${category}Status" -eq $status }).Count
  }
}
$summary = foreach ($category in @('HTTP','HTTPS','SPF','DMARC')) {
  "<div class='stat'><b>$(Encode-Html $category)</b><span class='good'>$($counts["${category}PASS"]) pass</span> · <span class='warn'>$($counts["${category}WARN"]) warn</span> · <span class='bad'>$($counts["${category}FAIL"]) fail</span></div>"
}
$html = @"
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Website Security Audit</title><style>
:root{color-scheme:light dark}body{font:15px system-ui,Segoe UI,sans-serif;margin:0;background:#f3f6fa;color:#172334}
main{max-width:1450px;margin:auto;padding:30px 22px}header{background:#152a47;color:white;padding:25px 30px;border-radius:14px}
h1{margin:0 0 8px;font-size:27px}.sub{color:#d7e5f5}.summary{display:flex;flex-wrap:wrap;gap:12px;margin:20px 0}
.stat{background:white;border:1px solid #dbe3ed;border-radius:10px;padding:15px 20px;min-width:180px}
.stat b{display:block;margin-bottom:8px}.good{color:#137a43}.warn{color:#946200}.bad{color:#b42318}
.tablewrap{overflow:auto;background:white;border:1px solid #dbe3ed;border-radius:12px}table{width:100%;border-collapse:collapse;text-align:left}
th{background:#eaf0f7;position:sticky;top:0}td,th{padding:14px;border-bottom:1px solid #e4eaf1;vertical-align:top;min-width:130px}
.detail{margin-top:8px;font-size:12px;line-height:1.5;overflow-wrap:anywhere;max-width:340px}
.badge{font-size:12px;font-weight:700;padding:4px 9px;border-radius:20px}.badge.PASS{background:#d9f7e6;color:#116338}
.badge.WARN{background:#fff1ca;color:#785400}.badge.FAIL{background:#ffe1df;color:#a21d18}
footer{font-size:12px;color:#596779;margin-top:18px;line-height:1.6}
@media(prefers-color-scheme:dark){body{background:#101827;color:#e6edf7}.stat,.tablewrap{background:#1c293c;border-color:#33445c}th{background:#2b3c54}td,th{border-color:#33445c}footer{color:#adbed3}}
</style></head><body><main><header><h1>Website Security Audit</h1><div class="sub">Generated $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | $($results.Count) domain(s)</div></header>
<section class="summary">$($summary -join "`n")</section>
<div class="tablewrap"><table><thead><tr><th>$($headings -join '</th><th>')</th></tr></thead><tbody>$($rowsHtml -join "`n")</tbody></table></div>
<footer>Read-only audit. HTTP requires a redirect to HTTPS; unavailable HTTP is WARN. TLS checks use system trust, hostname and expiry. SPF and DMARC checks are basic record/policy validation, not exhaustive RFC or mail authentication tests. DNS records are checked on each supplied hostname (use the mail domain for SPF/DMARC).</footer>
</main></body></html>
"@
[System.IO.File]::WriteAllText($htmlOut,$html,[System.Text.UTF8Encoding]::new($false))
Write-Host "HTML: $htmlOut" -ForegroundColor Green
Write-Host "CSV:  $csvOut" -ForegroundColor Green
$results | Select-Object Domain,HTTPStatus,HTTPSStatus,SPFStatus,DMARCStatus | Format-Table -AutoSize
