#requires -Version 7.0

<#
.SYNOPSIS
    VMware Guest OS Configuration Audit
    This script does not store any password the password needs to be entered when executed.

.DESCRIPTION
    Queries all VMs in vCenter and compares:
      - Configured Guest OS in vCenter
      - Actual/Detected Guest OS reported by VMware Tools

    Produces an HTML report highlighting mismatches.

    VMs ending in "_replica" are excluded.

.NOTES
    Requires VMware PowerCLI.
#>

param (
    [Parameter(Mandatory = $true)]
    [string]$vCenter,

    [string]$OutputFile = ".\VMware-GuestOS-Audit.html"
)


# ============================================================
# Import PowerCLI
# ============================================================

Import-Module VMware.VimAutomation.Core -ErrorAction Stop

Set-PowerCLIConfiguration `
    -InvalidCertificateAction Ignore `
    -Confirm:$false | Out-Null


# ============================================================
# Connect to vCenter
# ============================================================

Write-Host ""
Write-Host "Connecting to vCenter: $vCenter" -ForegroundColor Cyan

try {

    $credential = Get-Credential -Message "Enter vCenter credentials"

    $connection = Connect-VIServer `
        -Server $vCenter `
        -Credential $credential `
        -ErrorAction Stop
}
catch {

    Write-Host "Failed to connect to vCenter." -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red

    exit 1
}


# ============================================================
# Retrieve VMs
# Exclude replicas
# ============================================================

Write-Host ""
Write-Host "Retrieving virtual machines..." -ForegroundColor Cyan

$VMs = @(
    Get-VM |
        Where-Object {
            $_.Name -notlike "*_replica"
        } |
        Sort-Object Name
)

$TotalVMs = $VMs.Count

Write-Host "Found $TotalVMs virtual machines." -ForegroundColor Green


# ============================================================
# Function: Normalize OS
#
# Converts vCenter/VMware strings into something we can compare.
#
# Example:
# "Microsoft Windows Server 2019 (64-bit)"
# becomes
# "Windows Server 2019"
# ============================================================

function Get-NormalizedWindowsOS {

    param (
        [string]$OSName
    )

    if ([string]::IsNullOrWhiteSpace($OSName)) {
        return $null
    }

    switch -Regex ($OSName) {

        "Windows Server 2025" {
            return "Windows Server 2025"
        }

        "Windows Server 2022" {
            return "Windows Server 2022"
        }

        "Windows Server 2019" {
            return "Windows Server 2019"
        }

        "Windows Server 2016" {
            return "Windows Server 2016"
        }

        "Windows Server 2012 R2" {
            return "Windows Server 2012 R2"
        }

        "Windows Server 2012" {
            return "Windows Server 2012"
        }

        "Windows Server 2008 R2" {
            return "Windows Server 2008 R2"
        }

        "Windows 11" {
            return "Windows 11"
        }

        "Windows 10" {
            return "Windows 10"
        }

        default {
            return $OSName
        }
    }
}


# ============================================================
# Process VMs
# ============================================================

$Counter = 0

$Report = foreach ($VM in $VMs) {

    $Counter++

    Write-Progress `
        -Activity "Auditing Guest OS configuration" `
        -Status "$Counter / $TotalVMs - $($VM.Name)" `
        -PercentComplete (($Counter / $TotalVMs) * 100)

    Write-Host -NoNewline "[$Counter/$TotalVMs] "
    Write-Host $VM.Name -ForegroundColor Cyan

    $View = $VM.ExtensionData


    # --------------------------------------------------------
    # Configured Guest OS
    # --------------------------------------------------------

    $ConfiguredGuestID = $View.Config.GuestId

    $ConfiguredGuestOS = $View.Config.GuestFullName

    if ([string]::IsNullOrWhiteSpace($ConfiguredGuestOS)) {
        $ConfiguredGuestOS = "Unknown"
    }


    # --------------------------------------------------------
    # Actual Guest OS reported by VMware Tools
    # --------------------------------------------------------

    $DetectedGuestOS = $View.Guest.GuestFullName

    if ([string]::IsNullOrWhiteSpace($DetectedGuestOS)) {
        $DetectedGuestOS = "Unknown / VMware Tools unavailable"
    }


    # --------------------------------------------------------
    # VMware Tools
    # --------------------------------------------------------

    $ToolsRunning = $View.Guest.ToolsRunningStatus
    $ToolsVersion = $View.Guest.ToolsVersion
    $ToolsStatus  = $View.Guest.ToolsVersionStatus2


    # --------------------------------------------------------
    # Normalize both OS values
    # --------------------------------------------------------

    $NormalizedConfigured = Get-NormalizedWindowsOS $ConfiguredGuestOS
    $NormalizedDetected   = Get-NormalizedWindowsOS $DetectedGuestOS


    # --------------------------------------------------------
    # Compare
    # --------------------------------------------------------

    if ($VM.PowerState -eq "PoweredOff") {

        $Comparison = "Not Checked - Powered Off"
        $CSSClass = "unknown"
    }
    elseif ($ToolsRunning -ne "guestToolsRunning") {

        $Comparison = "Unable to Verify - Tools Not Running"
        $CSSClass = "warning"
    }
    elseif (
        $DetectedGuestOS -eq "Unknown / VMware Tools unavailable"
    ) {

        $Comparison = "Unable to Verify"
        $CSSClass = "warning"
    }
    elseif (
        $NormalizedConfigured -eq $NormalizedDetected
    ) {

        $Comparison = "Match"
        $CSSClass = "match"
    }
    else {

        $Comparison = "MISMATCH"
        $CSSClass = "mismatch"
    }


    # --------------------------------------------------------
    # IP Addresses
    # --------------------------------------------------------

    $IPAddresses = @(
        $View.Guest.Net |
            ForEach-Object {
                $_.IpAddress
            } |
            Where-Object {
                $_ -and
                $_ -notmatch "^fe80:" -and
                $_ -ne "127.0.0.1"
            }
    )

    if ($IPAddresses.Count -gt 0) {
        $IPAddress = $IPAddresses -join ", "
    }
    else {
        $IPAddress = "-"
    }


    # --------------------------------------------------------
    # Host
    # --------------------------------------------------------

    try {
        $ESXiHost = $VM.VMHost.Name
    }
    catch {
        $ESXiHost = "-"
    }


    # --------------------------------------------------------
    # Cluster
    # --------------------------------------------------------

    try {

        $Cluster = Get-Cluster -VM $VM -ErrorAction Stop |
            Select-Object -ExpandProperty Name
    }
    catch {

        $Cluster = "-"
    }


    # --------------------------------------------------------
    # Output object
    # --------------------------------------------------------

    [PSCustomObject]@{

        Name                  = $VM.Name

        PowerState            = $VM.PowerState

        ConfiguredGuestOS     = $ConfiguredGuestOS

        ConfiguredGuestID     = $ConfiguredGuestID

        DetectedGuestOS       = $DetectedGuestOS

        NormalizedConfigured  = $NormalizedConfigured

        NormalizedDetected    = $NormalizedDetected

        Comparison            = $Comparison

        ToolsRunning          = $ToolsRunning

        ToolsVersion          = $ToolsVersion

        ToolsStatus           = $ToolsStatus

        ESXiHost              = $ESXiHost

        Cluster               = $Cluster

        IPAddress             = $IPAddress

        CSSClass              = $CSSClass
    }
}

Write-Progress `
    -Activity "Auditing Guest OS configuration" `
    -Completed


# ============================================================
# Statistics
# ============================================================

$MatchCount = @(
    $Report |
        Where-Object {
            $_.Comparison -eq "Match"
        }
).Count


$MismatchCount = @(
    $Report |
        Where-Object {
            $_.Comparison -eq "MISMATCH"
        }
).Count


$UnableCount = @(
    $Report |
        Where-Object {
            $_.Comparison -like "Unable*"
        }
).Count


$PoweredOffCount = @(
    $Report |
        Where-Object {
            $_.Comparison -eq "Not Checked - Powered Off"
        }
).Count


# ============================================================
# HTML
# ============================================================

$Date = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

$HTML = @"
<!DOCTYPE html>

<html>

<head>

<meta charset="UTF-8">

<title>VMware Guest OS Audit</title>

<style>

body {

    font-family: Segoe UI, Arial, sans-serif;

    background: #f5f6f8;

    margin: 30px;

    color: #333;
}


h1 {

    margin-bottom: 5px;
}


.subtitle {

    color: #666;

    margin-bottom: 25px;
}


.summary {

    display: flex;

    gap: 15px;

    margin-bottom: 30px;

    flex-wrap: wrap;
}


.card {

    background: white;

    border-radius: 8px;

    padding: 20px;

    min-width: 170px;

    box-shadow: 0 2px 7px rgba(0,0,0,0.08);
}


.card-number {

    font-size: 28px;

    font-weight: bold;
}


.card-title {

    color: #666;

    margin-top: 5px;
}


.green {

    color: #198754;
}


.red {

    color: #dc3545;
}


.orange {

    color: #fd7e14;
}


.gray {

    color: #6c757d;
}


table {

    border-collapse: collapse;

    width: 100%;

    background: white;

    box-shadow: 0 2px 7px rgba(0,0,0,0.08);
}


th {

    background: #343a40;

    color: white;

    text-align: left;

    padding: 10px;

    position: sticky;

    top: 0;
}


td {

    padding: 9px;

    border-bottom: 1px solid #ddd;
}


tr:hover {

    background: #f1f1f1;
}


.match {

    color: #198754;

    font-weight: bold;
}


.mismatch {

    color: #dc3545;

    font-weight: bold;
}


.warning {

    color: #fd7e14;

    font-weight: bold;
}


.unknown {

    color: #6c757d;
}


.footer {

    margin-top: 20px;

    color: #888;

    font-size: 12px;
}


</style>

</head>


<body>


<h1>VMware Guest OS Configuration Audit</h1>


<div class="subtitle">

vCenter: $vCenter<br>

Generated: $Date<br>

Replica VMs excluded: *_replica

</div>


<div class="summary">


<div class="card">

<div class="card-number">$TotalVMs</div>

<div class="card-title">Total VMs</div>

</div>


<div class="card">

<div class="card-number green">$MatchCount</div>

<div class="card-title">OS Match</div>

</div>


<div class="card">

<div class="card-number red">$MismatchCount</div>

<div class="card-title">OS Mismatch</div>

</div>


<div class="card">

<div class="card-number orange">$UnableCount</div>

<div class="card-title">Unable to Verify</div>

</div>


<div class="card">

<div class="card-number gray">$PoweredOffCount</div>

<div class="card-title">Powered Off</div>

</div>


</div>


<table>


<thead>


<tr>

<th>VM</th>

<th>Power</th>

<th>Configured Guest OS</th>

<th>Detected Guest OS</th>

<th>Result</th>

<th>VMware Tools</th>

<th>Tools Version</th>

<th>ESXi Host</th>

<th>Cluster</th>

<th>IP Address</th>

</tr>


</thead>


<tbody>
"@


# ============================================================
# Create HTML rows
# ============================================================

foreach ($Item in $Report) {

    $HTML += @"

<tr>

<td>
$($Item.Name)
</td>

<td>
$($Item.PowerState)
</td>

<td>
$($Item.ConfiguredGuestOS)
</td>

<td>
$($Item.DetectedGuestOS)
</td>

<td class="$($Item.CSSClass)">
$($Item.Comparison)
</td>

<td>
$($Item.ToolsRunning)
</td>

<td>
$($Item.ToolsVersion)
</td>

<td>
$($Item.ESXiHost)
</td>

<td>
$($Item.Cluster)
</td>

<td>
$($Item.IPAddress)
</td>

</tr>

"@
}


$HTML += @"

</tbody>

</table>


<div class="footer">

Generated using VMware PowerCLI<br>

Guest OS detected through VMware Tools<br>

VMs ending in "_replica" are excluded.

</div>


</body>

</html>
"@


# ============================================================
# Save HTML
# ============================================================

$FullOutputPath =

    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
        $OutputFile
    )


$HTML |

    Out-File `
        -FilePath $FullOutputPath `
        -Encoding UTF8


# ============================================================
# Console results
# ============================================================

Write-Host ""

Write-Host "==========================================" `
    -ForegroundColor Green

Write-Host " VMware Guest OS Audit Completed" `
    -ForegroundColor Green

Write-Host "==========================================" `
    -ForegroundColor Green


Write-Host ""

Write-Host "Total VMs       : $TotalVMs"

Write-Host "OS Match        : $MatchCount" `
    -ForegroundColor Green

Write-Host "OS Mismatch     : $MismatchCount" `
    -ForegroundColor Red

Write-Host "Unable to Verify: $UnableCount" `
    -ForegroundColor Yellow

Write-Host "Powered Off     : $PoweredOffCount" `
    -ForegroundColor Gray


# ============================================================
# Show mismatches in console
# ============================================================

if ($MismatchCount -gt 0) {

    Write-Host ""

    Write-Host "Guest OS mismatches:" `
        -ForegroundColor Red

    $Report |

        Where-Object {
            $_.Comparison -eq "MISMATCH"
        } |

        Format-Table `
            Name,
            ConfiguredGuestOS,
            DetectedGuestOS `
            -AutoSize
}


Write-Host ""

Write-Host "Report: $FullOutputPath" `
    -ForegroundColor Cyan


# ============================================================
# Disconnect
# ============================================================

Disconnect-VIServer `
    -Server $connection `
    -Confirm:$false


# ============================================================
# Open report
# ============================================================

Start-Process $FullOutputPath
