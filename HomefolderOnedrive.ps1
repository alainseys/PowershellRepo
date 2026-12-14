<#
.SYNOPSIS
    Prepare or execute a per-user home-folder migration to OneDrive using Microsoft SPMT.
.DESCRIPTION
    Default: REPORT ONLY. Reads a semicolon-delimited mapping file with columns
    UserPrincipalName;SourceFolder;OneDriveUrl and validates each mapping.
    Produces a detailed inventory and a six-column CSV suitable for Microsoft
    Migration Manager bulk import. With -Execute, creates and starts actual
    SharePoint Migration Tool (SPMT) file-share migration tasks.
    Source files are NOT deleted. AD homeDirectory/homeDrive are NOT changed:
    OneDrive HTTPS URLs are not SMB UNC home-directory paths.
    A successful task submission does NOT prove all files migrated. Review SPMT
    results and reconcile before any user cutover or source retirement.
.PARAMETER MappingCsv
    Semicolon-delimited input CSV with explicit user-to-OneDrive mappings.
.PARAMETER SourceRoot
    Allowed source root, default \\zoutman.com\HomeFolders.
.PARAMETER ReportDirectory
    Directory for assessment and Migration Manager import files.
.PARAMETER Execute
    Register and start migration tasks. Without this switch, no migration occurs.
.PARAMETER ScanOnly
    With -Execute, SPMT scans content without migrating it.
.PARAMETER UserPrincipalName
    Optional exact UPN to pilot one mapped user.
.EXAMPLE
    .\Move-HomeFoldersToOneDrive.ps1
    Generates a mapping template if missing, otherwise performs a report only.
.EXAMPLE
    .\Move-HomeFoldersToOneDrive.ps1 -UserPrincipalName 'user@zoutman.com'
.EXAMPLE
    .\Move-HomeFoldersToOneDrive.ps1 -UserPrincipalName 'user@zoutman.com' -Execute -ScanOnly
.EXAMPLE
    .\Move-HomeFoldersToOneDrive.ps1 -UserPrincipalName 'user@zoutman.com' -Execute
.NOTES
    Requires Windows PowerShell 5.1 and SPMT installed for -Execute.
    Run interactively with a SharePoint/OneDrive migration administrator and
    an identity that has read access to the SMB source. Verify OneDrive sites
    have been provisioned and URLs are correct before execution.
    No passwords are embedded in the script.
#>
[CmdletBinding()]
param(
    [string]$MappingCsv = 'C:\Scripts\OneDriveMigration\mapping.csv',
    [string]$SourceRoot = '\\zoutman.com\HomeFolders',
    [string]$ReportDirectory = 'C:\Scripts\OneDriveMigration\Reports',
    [string]$UserPrincipalName,
    [switch]$Execute,
    [switch]$ScanOnly
)
$ErrorActionPreference = 'Stop'
try {
    if ($ScanOnly -and -not $Execute) { throw '-ScanOnly requires -Execute.' }
    New-Item -ItemType Directory -Path $ReportDirectory -Force | Out-Null
    if (-not (Test-Path -LiteralPath $MappingCsv -PathType Leaf)) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $MappingCsv) -Force | Out-Null
        'UserPrincipalName;SourceFolder;OneDriveUrl' | Set-Content -LiteralPath $MappingCsv -Encoding UTF8
        Write-Warning "Empty mapping template created: $MappingCsv. Fill in actual source folders and provisioned OneDrive URLs, then rerun."
        return
    }
    $mapping = @(Import-Csv -LiteralPath $MappingCsv -Delimiter ';')
    if ($mapping.Count -eq 0) { throw 'Mapping file contains no users.' }
    foreach ($column in @('UserPrincipalName','SourceFolder','OneDriveUrl')) {
        if ($mapping[0].PSObject.Properties.Name -notcontains $column) { throw "Missing mapping column: $column" }
    }
    if ($UserPrincipalName) { $mapping = @($mapping | Where-Object { $_.UserPrincipalName -ieq $UserPrincipalName }) }
    if ($mapping.Count -eq 0) { throw 'No users match the selected UPN.' }
    $root = $SourceRoot.TrimEnd('\')
    $results = [System.Collections.Generic.List[object]]::new()
    $approved = [System.Collections.Generic.List[object]]::new()
    $seenSources = @{}
    $seenUsers = @{}
    foreach ($m in $mapping) {
        $upn = ([string]$m.UserPrincipalName).Trim()
        $source = ([string]$m.SourceFolder).Trim().TrimEnd('\')
        $target = ([string]$m.OneDriveUrl).Trim().TrimEnd('/')
        $status = 'Ready'; $details = ''
        try {
            if ($upn -notmatch '^[^@\s]+@[^@\s]+$') { throw 'Invalid or missing UPN' }
            if (-not $source.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Source must be a child of SourceRoot' }
            # Prevent traversal outside root and overlapping/misassigned mappings.
            if (($source -split '[\\/]') -contains '..') { throw 'Source contains parent-directory traversal' }
            $uri = $null
            if (-not [uri]::TryCreate($target, [UriKind]::Absolute, [ref]$uri) -or
                $uri.Scheme -ne 'https' -or $uri.Host -notlike '*-my.sharepoint.com' -or
                $uri.AbsolutePath -notmatch '^/personal/[^/]+/?$') {
                throw 'Target must be an explicit personal OneDrive site URL (https://...-my.sharepoint.com/personal/...)'
            }
            if ($seenSources.ContainsKey($source.ToLowerInvariant()) -or $seenUsers.ContainsKey($upn.ToLowerInvariant())) {
                throw 'Duplicate source folder or user mapping'
            }
            $seenSources[$source.ToLowerInvariant()] = $true
            $seenUsers[$upn.ToLowerInvariant()] = $true
            if (-not (Test-Path -LiteralPath $source -PathType Container)) { throw 'Source folder not accessible' }
            $files = @(Get-ChildItem -LiteralPath $source -File -Recurse -Force -ErrorAction Stop)
            $bytes = ($files | Measure-Object -Property Length -Sum).Sum
            if ($null -eq $bytes) { $bytes = 0 }
            $approved.Add([pscustomobject]@{ UserPrincipalName=$upn; SourceFolder=$source; OneDriveUrl=$target })
            $details = 'Source accessible; OneDrive URL syntax checked (not remote existence)'
        } catch { $status = 'Blocked'; $details = $_.Exception.Message; $files = @(); $bytes = 0 }
        $results.Add([pscustomobject]@{
            UserPrincipalName=$upn; SourceFolder=$source; OneDriveUrl=$target
            Status=$status; FileCount=$files.Count; SizeGB=[math]::Round($bytes/1GB,3); Details=$details
        })
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $assessmentPath = Join-Path $ReportDirectory "Assessment-$stamp.csv"
    $bulkPath = Join-Path $ReportDirectory "MigrationManager-Import-$stamp.csv"
    $results | Export-Csv -LiteralPath $assessmentPath -Delimiter ';' -NoTypeInformation -Encoding UTF8
    # Six columns without headers, as documented for Migration Manager bulk upload.
    # Double quotes are escaped using standard CSV quoting.
    $lines = foreach ($m in $approved) {
        (@($m.SourceFolder,'','',$m.OneDriveUrl,'Documents','HomeFolder') |
            ForEach-Object { '"' + ([string]$_).Replace('"','""') + '"' }) -join ','
    }
    $lines | Set-Content -LiteralPath $bulkPath -Encoding UTF8
    Write-Host "Assessment: $assessmentPath"
    Write-Host "Migration Manager CSV: $bulkPath"
    $results | Format-Table UserPrincipalName,Status,FileCount,SizeGB,Details -AutoSize
    if (@($results | Where-Object Status -eq 'Blocked').Count -gt 0) {
        throw 'At least one mapping is blocked. Fix assessment before migration.'
    }
    if (-not $Execute) { Write-Host 'REPORT ONLY: no files migrated and no AD attributes changed.'; return }
    if ($PSVersionTable.PSVersion.Major -ne 5) { throw 'SPMT PowerShell requires Windows PowerShell 5.x.' }
    Import-Module Microsoft.SharePoint.MigrationTool.PowerShell -ErrorAction Stop
    # SPMT handles interactive authentication according to the installed version.
    # Do not use -Force: avoid overwriting a different active migration session.
    Register-SPMTMigration -ScanOnly ([bool]$ScanOnly) -ErrorAction Stop
    foreach ($m in $approved) {
        Add-SPMTTask -FileShareSource $m.SourceFolder -TargetSiteUrl $m.OneDriveUrl `
            -TargetList 'Documents' -TargetListRelativePath 'HomeFolder' -ErrorAction Stop
    }
    Start-SPMTMigration -ErrorAction Stop
    Write-Warning 'Migration submitted. Inspect Get-SPMTMigration and SPMT reports for completion/errors. Source files remain unchanged.'
} catch {
    Write-Error "Migration preparation/execution failed: $($_.Exception.Message)"
    exit 1
}
