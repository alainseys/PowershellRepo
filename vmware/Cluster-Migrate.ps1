#Requires -Version 7.0
<#
.SYNOPSIS
    Interactively migrate powered-on VMs between ESXi hosts using vCenter.
.DESCRIPTION
    Select a source host and a destination host by number, review powered-on VMs,
    and migrate selected VMs sequentially. Supports -WhatIf and a CSV audit log.
    Uses compute-only vMotion (shared storage required). Does not power off VMs.
.EXAMPLE
    .\Move-ClusterVMs.ps1 -VCenter vcenter.domain.be -WhatIf
.EXAMPLE
    .\Move-ClusterVMs.ps1 -VCenter vcenter.domain.be
#>
[CmdletBinding(SupportsShouldProcess=$true, ConfirmImpact='High')]
param(
    [string]$VCenter = 'vcenter.domain.be',
    [string]$Cluster,
    [string]$LogDirectory = 'C:\Scripts\Logs'
)

$ErrorActionPreference = 'Stop'
$viConnection = $null
$results = [System.Collections.Generic.List[object]]::new()

function Select-NumberedItem {
    param([Parameter(Mandatory)][object[]]$Items, [Parameter(Mandatory)][string]$Prompt)
    while ($true) {
        $answer = Read-Host "$Prompt (1-$($Items.Count), or Q to quit)"
        if ($answer -match '^(?i:q)$') { throw 'Cancelled by user.' }
        $index = 0
        if ([int]::TryParse($answer, [ref]$index) -and $index -ge 1 -and $index -le $Items.Count) {
            return $Items[$index - 1]
        }
        Write-Warning 'Enter a valid number from the list.'
    }
}

try {
    Import-Module VMware.VimAutomation.Core -ErrorAction Stop
    $viConnection = Connect-VIServer -Server $VCenter -ErrorAction Stop

    $hosts = if ($Cluster) {
        $clusters = @(Get-Cluster -Server $viConnection -Name $Cluster -ErrorAction Stop)
        if ($clusters.Count -ne 1) { throw "Cluster '$Cluster' is not unique." }
        @($clusters[0] | Get-VMHost -Server $viConnection)
    } else {
        @(Get-VMHost -Server $viConnection)
    }
    $hosts = @($hosts | Where-Object { $_.ConnectionState -eq 'Connected' -and $_.PowerState -eq 'PoweredOn' } | Sort-Object Name)
    if ($hosts.Count -lt 2) { throw 'At least two connected, powered-on ESXi hosts are required.' }

    Write-Host "`nAvailable ESXi hosts:" -ForegroundColor Cyan
    for ($i=0; $i -lt $hosts.Count; $i++) {
        Write-Host ('{0,3}. {1,-40} {2}' -f ($i+1),$hosts[$i].Name,$hosts[$i].ConnectionState)
    }
    $source = Select-NumberedItem -Items $hosts -Prompt 'Select SOURCE host'
    $destinations = @($hosts | Where-Object { $_.Id -ne $source.Id })
    Write-Host "`nAvailable DESTINATION hosts:" -ForegroundColor Cyan
    for ($i=0; $i -lt $destinations.Count; $i++) {
        Write-Host ('{0,3}. {1}' -f ($i+1),$destinations[$i].Name)
    }
    $destination = Select-NumberedItem -Items $destinations -Prompt 'Select DESTINATION host'

    $vms = @(Get-VM -Location $source -Server $viConnection | Where-Object { $_.PowerState -eq 'PoweredOn' -and $_.Name -notlike 'vCLS-*' } | Sort-Object Name)
    if ($vms.Count -eq 0) { Write-Warning "No eligible powered-on VMs on $($source.Name)."; return }

    Write-Host "`nPowered-on VMs on $($source.Name):" -ForegroundColor Cyan
    for ($i=0; $i -lt $vms.Count; $i++) {
        Write-Host ('{0,3}. {1,-45} {2}' -f ($i+1),$vms[$i].Name,$vms[$i].PowerState)
    }
    Write-Host 'Choose VM numbers separated by commas, or ALL. Press Q to cancel.' -ForegroundColor Yellow
    $selection = (Read-Host 'VM selection').Trim()
    if ($selection -match '^(?i:q)$') { throw 'Cancelled by user.' }
    if ($selection -ieq 'ALL') {
        $selected = @($vms)
    } else {
        $numbers = @($selection -split ',' | ForEach-Object { $_.Trim() })
        if ($numbers.Count -eq 0 -or @($numbers | Where-Object { $_ -notmatch '^\d+$' -or [long]$_ -lt 1 -or [long]$_ -gt $vms.Count }).Count -gt 0) {
            throw 'Invalid VM selection. Use comma-separated numbers from the list.'
        }
        $selected = @($numbers | Select-Object -Unique | ForEach-Object { $vms[[int]$_ - 1] })
    }
    Write-Host "`nSource:      $($source.Name)" -ForegroundColor Cyan
    Write-Host "Destination: $($destination.Name)" -ForegroundColor Cyan
    Write-Host "VMs:         $($selected.Count)" -ForegroundColor Cyan
    $selected | Select-Object Name,PowerState | Format-Table -AutoSize | Out-Host

    if (-not $WhatIfPreference) {
        $approval = Read-Host 'Type MIGRATE to approve these migrations'
        if ($approval -cne 'MIGRATE') { throw 'Cancelled: confirmation was not MIGRATE.' }
    }

    foreach ($vm in $selected) {
        $status = 'NotExecuted'; $details = 'Skipped by WhatIf or confirmation'
        try {
            if ($PSCmdlet.ShouldProcess($vm.Name, "vMotion from $($source.Name) to $($destination.Name)")) {
                Write-Host "Migrating $($vm.Name)..." -ForegroundColor Cyan
                # Synchronous migration prevents simultaneous host/storage pressure.
                Move-VM -VM $vm -Destination $destination -Server $viConnection -ErrorAction Stop | Out-Null
                $status = 'Succeeded'; $details = 'Move-VM completed'
                Write-Host "Completed: $($vm.Name)" -ForegroundColor Green
            }
        } catch {
            $status = 'Failed'; $details = $_.Exception.Message
            Write-Warning "Failed $($vm.Name): $details"
        }
        $results.Add([pscustomobject]@{
            Timestamp = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            VM = $vm.Name; Source = $source.Name; Destination = $destination.Name
            Status = $status; Details = $details
        })
    }
    $results | Format-Table VM,Status,Details -AutoSize | Out-Host
    if ($results.Count -gt 0) {
        if (-not (Test-Path -LiteralPath $LogDirectory -PathType Container)) {
            New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
        }
        $logFile = Join-Path $LogDirectory ('VM_Migration_{0}.csv' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
        $results | Export-Csv -LiteralPath $logFile -NoTypeInformation -Encoding utf8
        Write-Host "Audit log: $logFile" -ForegroundColor Cyan
    }
} finally {
    if ($null -ne $viConnection) {
        Disconnect-VIServer -Server $viConnection -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
    }
}
