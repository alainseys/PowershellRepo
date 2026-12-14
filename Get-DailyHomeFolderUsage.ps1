<#
.SYNOPSIS
    Analyseert SMB-openfiles CSV-snapshots en maakt een dagelijks HomeFolders-rapport.
.DESCRIPTION
    Leest CSV-bestanden van Get-DailySmbOpenFiles.ps1, filtert op rapportdatum
    en op het lokale pad, telt unieke accounts en rapporteert de top 10 paden.
    'Aantal waarnemingen' betekent het aantal CSV-snapshotregels, niet het aantal
    daadwerkelijke file-opens. Meerdere snapshots kunnen dezelfde open file bevatten.
    De rapporten tonen alleen gebruik dat tijdens snapshots zichtbaar was.
.PARAMETER InputDirectory
    Directory met SMB-OpenFiles-*.csv snapshots.
.PARAMETER OutputDirectory
    Directory voor dagelijkse rapporten.
.PARAMETER HomeFolderPath
    Lokale root, standaard F:\Data02\HomeFolders.
.PARAMETER Date
    Dag om te analyseren, standaard vandaag (lokale tijd).
.PARAMETER TopCount
    Aantal paden in het topoverzicht, standaard 10.
.PARAMETER PathLevel
    'HomeFolder' groepeert per directe submap onder de root;
    'FullPath' groepeert per volledig bestandspad.
.EXAMPLE
    .\Get-DailyHomeFolderUsage.ps1
.EXAMPLE
    .\Get-DailyHomeFolderUsage.ps1 -Date '2026-12-13' -PathLevel FullPath
.EXAMPLE
    .\Get-DailyHomeFolderUsage.ps1 -InputDirectory 'D:\SMB' -OutputDirectory 'D:\SMB\Daily' -HomeFolderPath 'F:\Data02\HomeFolders'
.NOTES
    Plan na de laatste CSV-collectie van de dag (bv. 23:59).
    Task Scheduler: powershell.exe -NoProfile -NonInteractive -File "C:\Scripts\SMBReports\Get-DailyHomeFolderUsage.ps1"
    Gebruik een account met leesrechten op de input en schrijfrechten op de output.
    Geen wijzigingen aan SMB-sessies of bestanden.
#>
[CmdletBinding()]
param(
    [string]$InputDirectory = 'C:\Scripts\SMBReports',
    [string]$OutputDirectory = 'C:\Scripts\SMBReports\Daily',
    [string]$HomeFolderPath = 'F:\Data02\HomeFolders',
    [datetime]$Date = (Get-Date).Date,
    [ValidateRange(1,1000)][int]$TopCount = 10,
    [ValidateSet('HomeFolder','FullPath')][string]$PathLevel = 'HomeFolder'
)
$ErrorActionPreference = 'Stop'
try {
    if (-not (Test-Path -LiteralPath $InputDirectory -PathType Container)) {
        throw "Inputdirectory bestaat niet: $InputDirectory"
    }
    New-Item -Path $OutputDirectory -ItemType Directory -Force | Out-Null
    $root = $HomeFolderPath.TrimEnd('\')
    $day = $Date.Date
    $dayEnd = $day.AddDays(1)
    $dateString = $day.ToString('yyyy-MM-dd')
    $csvFiles = @(Get-ChildItem -LiteralPath $InputDirectory -Filter 'SMB-OpenFiles-*.csv' -File | Sort-Object Name)
    $snapshots = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $observations = [System.Collections.Generic.List[object]]::new()
    $readErrors = 0
    foreach ($csv in $csvFiles) {
        # Use the timestamp in each row, not the file modification date.
        try {
            $records = @(Import-Csv -LiteralPath $csv.FullName -Delimiter ';' -ErrorAction Stop)
            if ($records.Count -gt 0 -and -not ($records[0].PSObject.Properties.Name -contains 'Timestamp')) {
                throw 'Kolom Timestamp ontbreekt'
            }
            foreach ($row in $records) {
                $time = [datetime]::MinValue
                if (-not [datetime]::TryParseExact([string]$row.Timestamp,'yyyy-MM-dd HH:mm:ss',
                    [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::None,[ref]$time)) { continue }
                if ($time -lt $day -or $time -ge $dayEnd) { continue }
                [void]$snapshots.Add($csv.FullName)
                $path = [string]$row.FullPath
                if (-not ($path.Equals($root,[StringComparison]::OrdinalIgnoreCase) -or
                    $path.StartsWith($root + '\',[StringComparison]::OrdinalIgnoreCase))) { continue }
                $relative = $path.Substring($root.Length).TrimStart('\')
                $parts = $relative -split '\\'
                $groupPath = if ($PathLevel -eq 'FullPath') { $path } elseif ($parts.Count -gt 1) {
                    $root + '\' + $parts[0]
                } else { $root }
                $observations.Add([pscustomobject]@{
                    Timestamp = $time
                    UserName = ([string]$row.UserName).Trim()
                    ComputerName = ([string]$row.ComputerName).Trim()
                    FullPath = $path
                    GroupPath = $groupPath
                })
            }
        } catch {
            $readErrors++
            Write-Warning "CSV overgeslagen: $($csv.FullName) - $($_.Exception.Message)"
        }
    }
    $users = @($observations | Where-Object { $_.UserName } | Select-Object -ExpandProperty UserName -Unique | Sort-Object)
    $top = @($observations | Group-Object GroupPath | Sort-Object -Property @{Expression='Count';Descending=$true}, @{Expression='Name';Descending=$false} | Select-Object -First $TopCount | ForEach-Object {
        [pscustomobject]@{ Path = $_.Name; Observations = $_.Count; UniqueUsers = @($_.Group | Where-Object UserName | Select-Object -ExpandProperty UserName -Unique).Count }
    })
    $usersPath = Join-Path $OutputDirectory "HomeFolders-Users-$dateString.csv"
    $topPath = Join-Path $OutputDirectory "HomeFolders-TopPaths-$dateString.csv"
    $summaryPath = Join-Path $OutputDirectory "HomeFolders-Summary-$dateString.csv"
    $usersRows = @($users | ForEach-Object {
        $u = $_
        $matches = @($observations | Where-Object { $_.UserName -eq $u })
        [pscustomobject]@{ UserName = $u; Computers = (@($matches | Where-Object ComputerName | Select-Object -ExpandProperty ComputerName -Unique) -join ', '); Observations = $matches.Count }
    })
    $summary = [pscustomobject]@{
        Date = $dateString
        HomeFolderPath = $root
        UniqueUsers = $users.Count
        Observations = $observations.Count
        SnapshotFilesWithRowsOnDate = $snapshots.Count
        InputFilesScanned = $csvFiles.Count
        CsvReadErrors = $readErrors
        TopGrouping = $PathLevel
    }
    function Export-Report([object[]]$Data,[string]$Path,[string[]]$Headers) {
        if ($Data.Count -gt 0) { $Data | Export-Csv -LiteralPath $Path -NoTypeInformation -Delimiter ';' -Encoding UTF8 }
        else { (($Headers | ForEach-Object { '"' + $_ + '"' }) -join ';') | Set-Content -LiteralPath $Path -Encoding UTF8 }
    }
    Export-Report -Data $usersRows -Path $usersPath -Headers @('UserName','Computers','Observations')
    Export-Report -Data $top -Path $topPath -Headers @('Path','Observations','UniqueUsers')
    Export-Report -Data @($summary) -Path $summaryPath -Headers @('Date','HomeFolderPath','UniqueUsers','Observations','SnapshotFilesWithRowsOnDate','InputFilesScanned','CsvReadErrors','TopGrouping')
    Write-Host "Datum: $dateString | Unieke gebruikers: $($users.Count) | Waarnemingen: $($observations.Count) | CSV fouten: $readErrors"
    $top | Format-Table -AutoSize
    Write-Host "Rapporten: $summaryPath ; $usersPath ; $topPath"
    if ($readErrors -gt 0) { exit 1 }
} catch {
    Write-Error "Analyse mislukt: $($_.Exception.Message)"
    exit 2
}
