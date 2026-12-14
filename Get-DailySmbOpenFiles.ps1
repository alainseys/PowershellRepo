<#
.SYNOPSIS
    Exports a daily snapshot of open SMB files on the local Windows file server.
.DESCRIPTION
    Uses Get-SmbOpenFile to report the user, client computer, and file path for
    each currently open SMB file. Creates one timestamped CSV per execution.
    This is a point-in-time inventory, not a history of every file accessed today.
    Run elevated on the SMB file server. No remote credentials are required.
.PARAMETER OutputDirectory
    Folder for CSV reports. Defaults to C:\Scripts\SMBReports.
.PARAMETER PathFilter
    Optional local directory path, e.g. F:\Data02\HomeFolders. Includes
    files directly in that folder and in all subfolders.
    Cannot be used together with ShareName.
.EXAMPLE
    .\Get-DailySmbOpenFiles.ps1 -PathFilter 'F:\Data02\HomeFolders'
.PARAMETER ShareName
    Optional exact SMB share name (for example Finance). When omitted, all shares
    are reported. The share is resolved using Get-SmbShare on the local server.
.EXAMPLE
    .\Get-DailySmbOpenFiles.ps1 -ShareName 'Finance'
.PARAMETER IncludeNonFileObjects
    Include SMB open objects that are not regular files (for example directories).
.EXAMPLE
    .\Get-DailySmbOpenFiles.ps1
.EXAMPLE
    .\Get-DailySmbOpenFiles.ps1 -OutputDirectory 'D:\Reports\SMB'
.EXAMPLE
    Get-Help .\Get-DailySmbOpenFiles.ps1 -Full
.NOTES
    Schedule daily in Windows Task Scheduler using an account with sufficient
    rights to query open SMB files (typically elevated administrator privileges).
    Task action:
      Program: powershell.exe
      Arguments: -NoProfile -NonInteractive -File "C:\Scripts\SMBReports\Get-DailySmbOpenFiles.ps1"
    Configure 'Run with highest privileges' and 'Run whether user is logged on or not'.
    CSV is created even if there are no open files (header only).
#>
[CmdletBinding()]
param(
    [string]$OutputDirectory = 'C:\Scripts\SMBReports',
    [string]$ShareName,
    [string]$PathFilter,
    [switch]$IncludeNonFileObjects
)

$ErrorActionPreference = 'Stop'
try {
    if (-not (Get-Command Get-SmbOpenFile -ErrorAction SilentlyContinue)) {
        throw 'Get-SmbOpenFile is unavailable. Run on a supported Windows SMB file server.'
    }

    if (-not [string]::IsNullOrWhiteSpace($ShareName) -and
        -not [string]::IsNullOrWhiteSpace($PathFilter)) {
        throw 'Specify either -ShareName or -PathFilter, not both.'
    }
    $shareRoot = $null
    if (-not [string]::IsNullOrWhiteSpace($ShareName)) {
        $share = Get-SmbShare -Name $ShareName -ErrorAction Stop
        if ($share.Count -ne 1) { throw "Share name must resolve to one share: $ShareName" }
        if (-not $share.Path) { throw "Share '$ShareName' has no local filesystem path." }
        $shareRoot = $share.Path.TrimEnd('\')
    }

    if (-not [string]::IsNullOrWhiteSpace($PathFilter)) {
        if (-not [System.IO.Path]::IsPathRooted($PathFilter)) {
            throw 'PathFilter must be an absolute local path.'
        }
        $shareRoot = [System.IO.Path]::GetFullPath($PathFilter).TrimEnd('\')
        if (-not (Test-Path -LiteralPath $shareRoot -PathType Container)) {
            throw "PathFilter directory does not exist: $shareRoot"
        }
    }

    New-Item -Path $OutputDirectory -ItemType Directory -Force | Out-Null
    $now = Get-Date
    $reportPath = Join-Path $OutputDirectory ('SMB-OpenFiles-{0}.csv' -f $now.ToString('yyyy-MM-dd_HH-mm-ss'))
    $files = @(Get-SmbOpenFile -ErrorAction Stop)
    if ($null -ne $shareRoot) {
        # Require a path boundary to avoid matching e.g. D:\FinanceOld.
        $files = @($files | Where-Object {
            $path = [string]$_.Path
            $path.Equals($shareRoot, [System.StringComparison]::OrdinalIgnoreCase) -or
            $path.StartsWith($shareRoot + '\', [System.StringComparison]::OrdinalIgnoreCase)
        })
    }
    if (-not $IncludeNonFileObjects) {
        $files = @($files | Where-Object { $_.Path -and -not $_.Path.EndsWith('\') })
    }

    $rows = @($files | ForEach-Object {
        [pscustomobject]@{
            Timestamp    = $now.ToString('yyyy-MM-dd HH:mm:ss')
            UserName     = $_.ClientUserName
            ComputerName = $_.ClientComputerName
            FileName     = if ($_.Path) { Split-Path -Path $_.Path -Leaf } else { '' }
            FullPath     = $_.Path
            SharePath    = $_.ShareRelativePath
            SessionId    = $_.SessionId
            FileId       = $_.FileId
        }
    } | Sort-Object UserName, ComputerName, FullPath)

    if ($rows.Count -gt 0) {
        $rows | Export-Csv -LiteralPath $reportPath -Delimiter ';' -NoTypeInformation -Encoding UTF8
    } else {
        # Write the header so an empty daily report still exists.
        '"Timestamp";"UserName";"ComputerName";"FileName";"FullPath";"SharePath";"SessionId";"FileId"' |
            Set-Content -LiteralPath $reportPath -Encoding UTF8
    }

    $uniqueUsers = @($rows | Where-Object { $_.UserName } | Select-Object -ExpandProperty UserName -Unique).Count
    Write-Host ('Report: {0}' -f $reportPath)
    Write-Host ('Share filter: {0}' -f $(if ($PathFilter) { $shareRoot } elseif ($ShareName) { $ShareName } else { 'All shares' }))
    Write-Host ('Open SMB files: {0}' -f $rows.Count)
    Write-Host ('Unique users: {0}' -f $uniqueUsers)
    exit 0
}
catch {
    Write-Error ('SMB reporting failed: {0}' -f $_.Exception.Message)
    exit 1
}
