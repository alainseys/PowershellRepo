#requires -Version 7.0

<#
.SYNOPSIS
    VMware Tools HTML Report
    This script does not store any password these need to be entered during execution

.DESCRIPTION
    Connects to VMware vCenter and generates an HTML report containing
    VMware Tools status for all virtual machines.

.NOTES
    Requires VMware PowerCLI.
#>

param (
    [Parameter(Mandatory = $true)]
    [string]$vCenter,

    [string]$OutputFile = "C:\temp\VMware-Tools-Report.html"
)

# ------------------------------------------------------------
# Import PowerCLI
# ------------------------------------------------------------

Import-Module VMware.VimAutomation.Core -ErrorAction Stop

# Optional:
# Ignore certificate warnings from vCenter itself
Set-PowerCLIConfiguration `
    -InvalidCertificateAction Ignore `
    -Confirm:$false | Out-Null


# ------------------------------------------------------------
# Connect to vCenter
# ------------------------------------------------------------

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


# ------------------------------------------------------------
# Retrieve VM information
# ------------------------------------------------------------

Write-Host ""
Write-Host "Retrieving virtual machines..." -ForegroundColor Cyan

$VMs = Get-VM | Sort-Object Name

$TotalVMs = $VMs.Count

Write-Host "Found $TotalVMs virtual machines." -ForegroundColor Green


$counter = 0

$Report = foreach ($VM in $VMs) {

    $counter++

    Write-Progress `
        -Activity "Checking VMware Tools" `
        -Status "$counter / $TotalVMs - $($VM.Name)" `
        -PercentComplete (($counter / $TotalVMs) * 100)

    Write-Host "[$counter/$TotalVMs] $($VM.Name)" -ForegroundColor Gray

    $view = $VM.ExtensionData

    # --------------------------------------------------------
    # VMware Tools information
    # --------------------------------------------------------

    $ToolsStatus = $view.Guest.ToolsStatus
    $ToolsVersionStatus = $view.Guest.ToolsVersionStatus2
    $ToolsRunningStatus = $view.Guest.ToolsRunningStatus
    $ToolsVersion = $view.Guest.ToolsVersion

    # Friendly status
    switch ($ToolsVersionStatus) {

        "guestToolsCurrent" {
            $FriendlyStatus = "Current"
            $CSSClass = "current"
        }

        "guestToolsNeedUpgrade" {
            $FriendlyStatus = "Upgrade Available"
            $CSSClass = "upgrade"
        }

        "guestToolsNotInstalled" {
            $FriendlyStatus = "Not Installed"
            $CSSClass = "critical"
        }

        "guestToolsUnmanaged" {
            $FriendlyStatus = "Unmanaged"
            $CSSClass = "warning"
        }

        "guestToolsBlacklisted" {
            $FriendlyStatus = "Blacklisted"
            $CSSClass = "critical"
        }

        "guestToolsTooNew" {
            $FriendlyStatus = "Newer Than Host"
            $CSSClass = "warning"
        }

        "guestToolsSupportedNew" {
            $FriendlyStatus = "Supported / New"
            $CSSClass = "current"
        }

        "guestToolsSupportedOld" {
            $FriendlyStatus = "Supported / Old"
            $CSSClass = "upgrade"
        }

        default {
            $FriendlyStatus = if ($ToolsVersionStatus) {
                $ToolsVersionStatus
            }
            else {
                "Unknown"
            }

            $CSSClass = "unknown"
        }
    }


    # --------------------------------------------------------
    # IP Addresses
    # --------------------------------------------------------

    $IPAddresses = @(
        $view.Guest.Net |
            ForEach-Object { $_.IpAddress } |
            Where-Object {
                $_ -and
                $_ -notmatch "^fe80:" -and
                $_ -ne "127.0.0.1"
            }
    )

    if ($IPAddresses.Count -eq 0) {
        $IPAddress = "-"
    }
    else {
        $IPAddress = $IPAddresses -join ", "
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
    # Boot time
    # --------------------------------------------------------

    if ($view.Runtime.BootTime) {
        $BootTime = $view.Runtime.BootTime.ToString("yyyy-MM-dd HH:mm")
    }
    else {
        $BootTime = "-"
    }


    # --------------------------------------------------------
    # Create report object
    # --------------------------------------------------------

    [PSCustomObject]@{

        Name                = $VM.Name
        PowerState          = $VM.PowerState
        GuestOS             = $view.Guest.GuestFullName
        ToolsStatus         = $FriendlyStatus
        ToolsRawStatus      = $ToolsStatus
        ToolsVersionStatus  = $ToolsVersionStatus
        ToolsRunningStatus  = $ToolsRunningStatus
        ToolsVersion        = $ToolsVersion
        ESXiHost            = $VM.VMHost.Name
        Cluster             = $Cluster
        IPAddress           = $IPAddress
        BootTime            = $BootTime
        CSSClass            = $CSSClass
    }
}

Write-Progress -Activity "Checking VMware Tools" -Completed


# ------------------------------------------------------------
# Statistics
# ------------------------------------------------------------

$CurrentCount = @(
    $Report | Where-Object ToolsStatus -eq "Current"
).Count

$UpgradeCount = @(
    $Report | Where-Object ToolsStatus -eq "Upgrade Available"
).Count

$NotInstalledCount = @(
    $Report | Where-Object ToolsStatus -eq "Not Installed"
).Count

$NotRunningCount = @(
    $Report | Where-Object {
        $_.ToolsRunningStatus -ne "guestToolsRunning"
    }
).Count


# ------------------------------------------------------------
# HTML
# ------------------------------------------------------------

$Date = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

$HTML = @"
<!DOCTYPE html>
<html>

<head>

<meta charset="UTF-8">

<title>VMware Tools Report</title>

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
    min-width: 160px;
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
    color: #28a745;
}

.orange {
    color: #f39c12;
}

.red {
    color: #dc3545;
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

.status {
    font-weight: bold;
}

.current {
    color: #198754;
}

.upgrade {
    color: #fd7e14;
}

.warning {
    color: #d39e00;
}

.critical {
    color: #dc3545;
}

.unknown {
    color: #6c757d;
}

.poweredOff {
    color: #999;
}

.footer {
    margin-top: 20px;
    color: #888;
    font-size: 12px;
}

</style>

</head>

<body>

<h1>VMware Tools Status Report</h1>

<div class="subtitle">
vCenter: $vCenter<br>
Generated: $Date
</div>


<div class="summary">

<div class="card">
<div class="card-number">$TotalVMs</div>
<div class="card-title">Total VMs</div>
</div>

<div class="card">
<div class="card-number green">$CurrentCount</div>
<div class="card-title">Tools Current</div>
</div>

<div class="card">
<div class="card-number orange">$UpgradeCount</div>
<div class="card-title">Upgrade Available</div>
</div>

<div class="card">
<div class="card-number red">$NotInstalledCount</div>
<div class="card-title">Tools Not Installed</div>
</div>

<div class="card">
<div class="card-number red">$NotRunningCount</div>
<div class="card-title">Tools Not Running</div>
</div>

</div>


<table>

<thead>

<tr>
<th>VM</th>
<th>Power</th>
<th>Guest OS</th>
<th>Tools Status</th>
<th>Tools Version</th>
<th>Running Status</th>
<th>ESXi Host</th>
<th>Cluster</th>
<th>IP Address</th>
<th>Last Boot</th>
</tr>

</thead>

<tbody>
"@


foreach ($item in $Report) {

    $RowClass = ""

    if ($item.PowerState -eq "PoweredOff") {
        $RowClass = "poweredOff"
    }

    $HTML += @"

<tr class="$RowClass">

<td>$($item.Name)</td>

<td>
$($item.PowerState)
</td>

<td>
$($item.GuestOS)
</td>

<td class="status $($item.CSSClass)">
$($item.ToolsStatus)
</td>

<td>
$($item.ToolsVersion)
</td>

<td>
$($item.ToolsRunningStatus)
</td>

<td>
$($item.ESXiHost)
</td>

<td>
$($item.Cluster)
</td>

<td>
$($item.IPAddress)
</td>

<td>
$($item.BootTime)
</td>

</tr>

"@

}


$HTML += @"

</tbody>

</table>

<div class="footer">

Generated using VMware PowerCLI<br>
vCenter: $vCenter

</div>

</body>
</html>
"@


# ------------------------------------------------------------
# Save report
# ------------------------------------------------------------

$FullOutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputFile)

$HTML | Out-File `
    -FilePath $FullOutputPath `
    -Encoding UTF8


Write-Host ""
Write-Host "==========================================" -ForegroundColor Green
Write-Host " VMware Tools report completed" -ForegroundColor Green
Write-Host "==========================================" -ForegroundColor Green

Write-Host ""
Write-Host "Total VMs           : $TotalVMs"
Write-Host "Tools Current       : $CurrentCount" -ForegroundColor Green
Write-Host "Upgrade Available   : $UpgradeCount" -ForegroundColor Yellow
Write-Host "Not Installed       : $NotInstalledCount" -ForegroundColor Red
Write-Host "Tools Not Running   : $NotRunningCount" -ForegroundColor Red

Write-Host ""
Write-Host "Report: $FullOutputPath" -ForegroundColor Cyan


# ------------------------------------------------------------
# Disconnect
# ------------------------------------------------------------

Disconnect-VIServer `
    -Server $connection `
    -Confirm:$false


# ------------------------------------------------------------
# Open HTML report
# ------------------------------------------------------------

Start-Process $FullOutputPath
