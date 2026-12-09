#Requires -Modules VMware.VimAutomation.Core
#Reauires Powershell7 to call the modules
# install https://www.powershellgallery.com/packages/VMware.VimAutomation.Core/13.3.0.24145081 the nupkg
# ---------------------------------------------------------------------------------------------------------

<#
.SYNOPSIS
    VMware Tools Auto-Update Policy Management

.DESCRIPTION
    Configures VMware Tools upgrade policies based on vCenter tags.

    Category: VMware-Tools
    Tag:      Exclude-AutoUpdate

    Tagged VMs:
        manual

    Untagged VMs:
        upgradeAtPowerCycle

    Default mode: Report only
    Apply mode:   Changes VM configuration

.EXAMPLE
    .\VMwareTools-Policy.ps1

    Generate reports without making changes.

.EXAMPLE
    .\VMwareTools-Policy.ps1 -vcenter yourhost -Apply

    Apply configuration changes and generate reports.
#>
# ==========================================
# INITIALIZE VMWARE POWERCLI
# ==========================================
[CmdletBinding(SupportsShouldProcess=$true, ConfirmImpact='High')]
param(
    [Parameter(Mandatory=$true)][string]$VCenter,
    [switch]$Apply,
    [string]$ReportPath = 'C:\Reports',
    [string]$TagCategory = 'VMware-Tools',
    [string]$ExcludeTag = 'Exclude-AutoUpdate'
)
$ErrorActionPreference = 'Stop'

# Import portable modules only after the param block.
$initFile = Join-Path $PSScriptRoot 'init.ps1'
if (-not (Test-Path -LiteralPath $initFile -PathType Leaf)) {
    throw "Missing initialization script: $initFile"
}
. $initFile


# ============================================================
# CONFIGURATION
# ============================================================

$TagCategory = "VMware-Tools"
$ExcludeTag  = "Exclude-AutoUpdate"

$Timestamp = Get-Date -Format "yyyyMMdd-HHmmss"

$HTMLReport = Join-Path $ReportPath "VMwareTools-$Timestamp.html"
$CSVReport  = Join-Path $ReportPath "VMwareTools-$Timestamp.csv"

# ============================================================
# INITIALIZATION
# ============================================================

New-Item -Path $ReportPath -ItemType Directory -Force |
    Out-Null

$Results = [System.Collections.Generic.List[object]]::new()

$Mode = if ($Apply) { "APPLY CHANGES" } else { "REPORT ONLY" }

Write-Host ""
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host " VMware Tools Auto-Update Policy Management"
Write-Host " Mode: $Mode"
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host ""

$Connection = $null

try {

    # ========================================================
    # CONNECT TO VCENTER
    # ========================================================

    $Connection = Connect-VIServer `
        -Server $vCenter `
        -ErrorAction Stop

    # ========================================================
    # VALIDATE EXCLUSION TAG
    # ========================================================

    $Category = Get-TagCategory `
        -Name $TagCategory `
        -Server $Connection `
        -ErrorAction Stop

    $Tag = Get-Tag `
        -Category $Category `
        -Name $ExcludeTag `
        -Server $Connection `
        -ErrorAction Stop

    if (@($Tag).Count -ne 1) {
        throw "Expected exactly one exclusion tag."
    }

    Write-Host "Exclusion tag validated." -ForegroundColor Green

    # ========================================================
    # RETRIEVE VIRTUAL MACHINES
    # ========================================================

    $VMs = @(Get-VM -Server $Connection | Sort-Object Name)

    Write-Host "Found $($VMs.Count) virtual machines."
    Write-Host ""

    # ========================================================
    # PROCESS VIRTUAL MACHINES
    # ========================================================

    foreach ($VM in $VMs) {

        Write-Host "Processing: $($VM.Name)" -ForegroundColor Cyan

        $TagStatus = "Unknown"
        $CurrentPolicy = "Unknown"
        $DesiredPolicy = "Unknown"
        $FinalPolicy = "Unknown"
        $Status = "Error"
        $ErrorMessage = ""

        try {

            # ------------------------------------------------
            # CHECK TAG ASSIGNMENTS
            # ------------------------------------------------

            $AssignedTags = @(
                Get-TagAssignment `
                    -Entity $VM `
                    -Server $Connection `
                    -ErrorAction Stop
            )

            $IsExcluded = @(
                $AssignedTags | Where-Object {
                    $_.Tag.Id -eq $Tag.Id
                }
            ).Count -gt 0

            if ($IsExcluded) {

                $DesiredPolicy = "manual"
                $TagStatus = "Excluded"

            }
            else {

                $DesiredPolicy = "upgradeAtPowerCycle"
                $TagStatus = "Included"

            }

            # ------------------------------------------------
            # READ CURRENT CONFIGURATION
            # ------------------------------------------------

            $VMView = Get-View `
                -Id $VM.Id `
                -Server $Connection `
                -ErrorAction Stop

            $CurrentPolicy = [string](
                $VMView.Config.Tools.ToolsUpgradePolicy
            )

            $FinalPolicy = $CurrentPolicy

            # ------------------------------------------------
            # COMPARE POLICIES
            # ------------------------------------------------

            if ($CurrentPolicy -eq $DesiredPolicy) {

                $Status = "Compliant"

                Write-Host "  Already compliant." `
                    -ForegroundColor Green

            }
            elseif (-not $Apply) {

                $Status = "Change Required"

                Write-Host "  Change required:" `
                    -ForegroundColor Yellow

                Write-Host "  Current: $CurrentPolicy"
                Write-Host "  Desired: $DesiredPolicy"

            }
            else {

                # --------------------------------------------
                # APPLY CONFIGURATION CHANGE
                # --------------------------------------------

                Write-Host "  Applying configuration..." `
                    -ForegroundColor Yellow

                $Spec = New-Object VMware.Vim.VirtualMachineConfigSpec

                $Spec.Tools = New-Object VMware.Vim.ToolsConfigInfo

                $Spec.Tools.ToolsUpgradePolicy = $DesiredPolicy

                # ReconfigVM_Task is asynchronous.
                # Wait for completion before verifying.

                $TaskMoRef = $VMView.ReconfigVM_Task($Spec)

                $Task = Get-Task `
                    -Id "Task-$($TaskMoRef.Value)" `
                    -Server $Connection `
                    -ErrorAction Stop

                $Task | Wait-Task -ErrorAction Stop | Out-Null

                # --------------------------------------------
                # VERIFY CONFIGURATION
                # --------------------------------------------

                $VMView.UpdateViewData("Config.Tools.ToolsUpgradePolicy")

                $FinalPolicy = [string](
                    $VMView.Config.Tools.ToolsUpgradePolicy
                )

                if ($FinalPolicy -eq $DesiredPolicy) {

                    $Status = "Updated"

                    Write-Host "  Successfully updated." `
                        -ForegroundColor Green

                }
                else {

                    $Status = "Verification Failed"

                    Write-Warning "Policy verification failed for $($VM.Name)"

                }
            }

        }
        catch {

            $Status = "Error"
            $ErrorMessage = $_.Exception.Message

            Write-Warning "Failed to process $($VM.Name): $ErrorMessage"

        }

        # ----------------------------------------------------
        # STORE RESULT
        # ----------------------------------------------------

        $Results.Add([PSCustomObject]@{

            VMName        = $VM.Name
            PowerState    = [string]$VM.PowerState
            ExclusionTag  = $TagStatus
            CurrentPolicy = $CurrentPolicy
            DesiredPolicy = $DesiredPolicy
            FinalPolicy   = $FinalPolicy
            Status        = $Status
            ErrorMessage  = $ErrorMessage

        })

    }

}
finally {

    if ($Connection) {

        Disconnect-VIServer `
            -Server $Connection `
            -Confirm:$false `
            -ErrorAction SilentlyContinue

    }

}

# ============================================================
# SUMMARY
# ============================================================

$TotalVMs = $Results.Count

$Compliant = @(
    $Results | Where-Object Status -eq "Compliant"
).Count

$Updated = @(
    $Results | Where-Object Status -eq "Updated"
).Count

$ChangesRequired = @(
    $Results | Where-Object Status -eq "Change Required"
).Count

$Excluded = @(
    $Results | Where-Object ExclusionTag -eq "Excluded"
).Count

$Errors = @(
    $Results | Where-Object {
        $_.Status -in @("Error", "Verification Failed")
    }
).Count
# ============================================================
# CONSOLE OUTPUT
# ============================================================

Write-Host ""
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host " SUMMARY"
Write-Host "==============================================" -ForegroundColor Cyan

Write-Host "Total VMs:        $TotalVMs"
Write-Host "Compliant:        $Compliant" -ForegroundColor Green
Write-Host "Updated:          $Updated" -ForegroundColor Green
Write-Host "Changes Required: $ChangesRequired" -ForegroundColor Yellow
Write-Host "Excluded:         $Excluded"
Write-Host "Errors:           $Errors" -ForegroundColor Red

# ============================================================
# CSV REPORT
# ============================================================

$Results |
    Export-Csv `
        -Path $CSVReport `
        -NoTypeInformation `
        -Encoding UTF8

# ============================================================
# HTML REPORT
# ============================================================

$CSS = @"
<style>
body {
    font-family: Segoe UI, Arial, sans-serif;
    background: #f4f6f9;
    padding: 30px;
    color: #333;
}

h1 {
    color: #1e3a5f;
}

.summary {
    display: flex;
    gap: 15px;
    margin-bottom: 25px;
    flex-wrap: wrap;
}

.card {
    background: white;
    padding: 20px;
    border-radius: 8px;
    min-width: 140px;
    box-shadow: 0 2px 6px rgba(0,0,0,0.1);
}

.card h2 {
    margin: 0;
    font-size: 28px;
}

table {
    width: 100%;
    border-collapse: collapse;
    background: white;
}

th {
    background: #1e3a5f;
    color: white;
    padding: 12px;
    text-align: left;
}

td {
    padding: 10px;
    border-bottom: 1px solid #ddd;
}

tr:hover {
    background: #f1f5f9;
}

.compliant {
    color: green;
    font-weight: bold;
}

.updated {
    color: #047857;
    font-weight: bold;
}

.change {
    color: #d97706;
    font-weight: bold;
}

.error {
    color: red;
    font-weight: bold;
}
</style>
"@

$HTMLRows = foreach ($Result in $Results) {

    $Class = switch ($Result.Status) {

        "Compliant"       { "compliant" }
        "Updated"         { "updated" }
        "Change Required" { "change" }
        default           { "error" }

    }

    $Cells = @(
        $Result.VMName
        $Result.PowerState
        $Result.ExclusionTag
        $Result.CurrentPolicy
        $Result.DesiredPolicy
        $Result.FinalPolicy
        $Result.Status
        $Result.ErrorMessage
    ) | ForEach-Object {
        [System.Net.WebUtility]::HtmlEncode([string]$_)
    }
# ============================================================
# HTML BUILD
# ============================================================

    @"
<tr>
<td>$($Cells[0])</td>
<td>$($Cells[1])</td>
<td>$($Cells[2])</td>
<td>$($Cells[3])</td>
<td>$($Cells[4])</td>
<td>$($Cells[5])</td>
<td class="$Class">$($Cells[6])</td>
<td>$($Cells[7])</td>
</tr>
"@

}

$HTML = @"
<html>
<head>
<meta charset="UTF-8">
<title>VMware Tools Policy Report</title>
$CSS
</head>
<body>

<h1>VMware Tools Auto-Update Policy</h1>

<p><strong>vCenter:</strong> $([System.Net.WebUtility]::HtmlEncode($vCenter))</p>
<p><strong>Generated:</strong> $(Get-Date -Format "yyyy-MM-dd HH:mm:ss")</p>
<p><strong>Mode:</strong> $Mode</p>

<div class="summary">

<div class="card">
<h2>$TotalVMs</h2>
<p>Total VMs</p>
</div>

<div class="card">
<h2>$Compliant</h2>
<p>Compliant</p>
</div>

<div class="card">
<h2>$Updated</h2>
<p>Updated</p>
</div>

<div class="card">
<h2>$ChangesRequired</h2>
<p>Changes Required</p>
</div>

<div class="card">
<h2>$Excluded</h2>
<p>Excluded</p>
</div>

<div class="card">
<h2>$Errors</h2>
<p>Errors</p>
</div>

</div>

<table>
<thead>
<tr>
<th>VM Name</th>
<th>Power State</th>
<th>Exclusion Tag</th>
<th>Original Policy</th>
<th>Desired Policy</th>
<th>Final Policy</th>
<th>Status</th>
<th>Error</th>
</tr>
</thead>
<tbody>
$($HTMLRows -join "`n")
</tbody>
</table>

</body>
</html>
"@

$HTML | Out-File -FilePath $HTMLReport -Encoding UTF8

Write-Host ""
Write-Host "HTML report: $HTMLReport" -ForegroundColor Green
Write-Host "CSV report:  $CSVReport" -ForegroundColor Green

Write-Host ""
Write-Host "Completed in mode: $Mode" -ForegroundColor Cyan