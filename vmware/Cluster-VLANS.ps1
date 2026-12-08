#Requires -Version 7.0

<#
.SYNOPSIS
    Deploys VLAN port groups across VMware ESXi hosts in a cluster.

.DESCRIPTION
    Reads VLAN definitions from a CSV file and creates standard
    virtual port groups on matching standard vSwitches.

    Features:
    - CSV validation
    - VLAN ID validation
    - Cluster-wide deployment
    - Existing port group detection
    - VLAN conflict detection
    - WhatIf / Confirm support
    - CSV logging
    - Per-host error handling

    Existing port groups are never modified or deleted.

.PARAMETER VCenter
    VMware vCenter Server hostname or IP address.

.PARAMETER Cluster
    Target VMware cluster name.

.PARAMETER CSVPath
    Path to the VLAN configuration CSV file.

.PARAMETER LogPath
    Directory for deployment reports.

.EXAMPLE
    .\Add-ClusterVLANs.ps1 `
        -VCenter "vcenter.domain.local" `
        -Cluster "Production" `
        -CSVPath "C:\Scripts\VLAN_LIST.csv" `
        -WhatIf

.EXAMPLE
    .\Add-ClusterVLANs.ps1 `
        -VCenter "vcenter.domain.local" `
        -Cluster "Production" `
        -CSVPath "C:\Scripts\VLAN_LIST.csv"

.NOTES
    Requires VMware PowerCLI.

    Supports standard vSwitches only.
    Does not configure distributed port groups.
#>

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory = $true)]
    [string]$VCenter,

    [Parameter(Mandatory = $true)]
    [string]$Cluster,

    [Parameter(Mandatory = $true)]
    [string]$CSVPath,

    [Parameter()]
    [string]$LogPath = "C:\Scripts\Logs"
)

$ErrorActionPreference = "Stop"

$Results = [System.Collections.Generic.List[object]]::new()
$Connection = $null

function Write-Status {
    param(
        [string]$Message,

        [ValidateSet("INFO", "SUCCESS", "WARNING", "ERROR")]
        [string]$Level = "INFO"
    )

    $Color = switch ($Level) {
        "INFO"    { "Cyan" }
        "SUCCESS" { "Green" }
        "WARNING" { "Yellow" }
        "ERROR"   { "Red" }
    }

    $Timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

    Write-Host "[$Timestamp] [$Level] $Message" -ForegroundColor $Color
}

function Add-Result {
    param(
        [string]$VMHost,
        [string]$vSwitch,
        [string]$VLANName,
        [int]$VLANID,
        [string]$Status,
        [string]$Message
    )

    $Results.Add([PSCustomObject]@{
        Timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        VMHost    = $VMHost
        vSwitch   = $vSwitch
        VLANName  = $VLANName
        VLANID    = $VLANID
        Status    = $Status
        Message   = $Message
    })
}

try {

    # --------------------------------------------------
    # 1. Validate CSV file
    # --------------------------------------------------

    Write-Status "Validating CSV configuration..."

    if (-not (Test-Path -LiteralPath $CSVPath -PathType Leaf)) {
        throw "CSV file not found: $CSVPath"
    }

    $VLANs = @(Import-Csv -LiteralPath $CSVPath)

    if ($VLANs.Count -eq 0) {
        throw "The CSV file contains no VLAN definitions."
    }

    $RequiredColumns = @(
        "vSwitch",
        "VLANname",
        "VLANid"
    )

    foreach ($Column in $RequiredColumns) {

        if ($Column -notin $VLANs[0].PSObject.Properties.Name) {
            throw "Missing required CSV column: $Column"
        }
    }

    $ValidatedVLANs = @(
        foreach ($VLAN in $VLANs) {

            $SwitchName = [string]$VLAN.vSwitch
            $PortGroupName = [string]$VLAN.VLANname
            $VLANID = 0

            if (
                [string]::IsNullOrWhiteSpace($SwitchName) -or
                [string]::IsNullOrWhiteSpace($PortGroupName)
            ) {
                throw "CSV contains an empty vSwitch or VLANname."
            }

            if (-not [int]::TryParse($VLAN.VLANid, [ref]$VLANID)) {
                throw "Invalid VLAN ID: $($VLAN.VLANid)"
            }

            if ($VLANID -lt 0 -or $VLANID -gt 4095) {
                throw "VLAN ID must be between 0 and 4095: $VLANID"
            }

            [PSCustomObject]@{
                vSwitch  = $SwitchName.Trim()
                VLANname = $PortGroupName.Trim()
                VLANid   = $VLANID
            }
        }
    )

    # Detect duplicate or conflicting CSV entries.
    $DuplicateGroups = @(
        $ValidatedVLANs |
            Group-Object vSwitch, VLANname |
            Where-Object Count -gt 1
    )

    if ($DuplicateGroups.Count -gt 0) {
        throw "CSV contains duplicate vSwitch/VLANname combinations."
    }

    Write-Status "Validated $($ValidatedVLANs.Count) VLAN definitions." "SUCCESS"

    # --------------------------------------------------
    # 2. Prepare logging
    # --------------------------------------------------

    if (-not (Test-Path -LiteralPath $LogPath)) {
        New-Item -ItemType Directory -Path $LogPath -Force |
            Out-Null
    }

    $Timestamp = Get-Date -Format "yyyyMMdd_HHmmss"

    $ReportFile = Join-Path $LogPath "VLAN_Deployment_$Timestamp.csv"

    # --------------------------------------------------
    # 3. Load VMware PowerCLI
    # --------------------------------------------------

    Write-Status "Loading VMware PowerCLI..."

    Import-Module VMware.VimAutomation.Core -ErrorAction Stop

    # --------------------------------------------------
    # 4. Connect to vCenter
    # --------------------------------------------------

    Write-Status "Connecting to vCenter: $VCenter"

    $Connection = Connect-VIServer `
        -Server $VCenter `
        -ErrorAction Stop

    Write-Status "Connected to $VCenter" "SUCCESS"

    # --------------------------------------------------
    # 5. Retrieve cluster and hosts
    # --------------------------------------------------

    $TargetCluster = Get-Cluster `
        -Server $Connection `
        -Name $Cluster `
        -ErrorAction Stop

    $VMHosts = @(
        $TargetCluster |
            Get-VMHost |
            Sort-Object Name
    )

    if ($VMHosts.Count -eq 0) {
        throw "No ESXi hosts found in cluster $Cluster."
    }

    Write-Status "Found $($VMHosts.Count) ESXi hosts."

    # --------------------------------------------------
    # 6. Process VLAN definitions
    # --------------------------------------------------

    foreach ($VLAN in $ValidatedVLANs) {

        Write-Status "Processing $($VLAN.VLANname) (VLAN $($VLAN.VLANid))"

        foreach ($VMHost in $VMHosts) {

            $HostName = $VMHost.Name

            try {

                # Retrieve the standard vSwitch.
                $VirtualSwitch = Get-VirtualSwitch `
                    -VMHost $VMHost `
                    -Standard `
                    -Name $VLAN.vSwitch `
                    -ErrorAction SilentlyContinue

                if (-not $VirtualSwitch) {

                    Write-Status "vSwitch $($VLAN.vSwitch) not found on $HostName" "WARNING"

                    Add-Result `
                        -VMHost $HostName `
                        -vSwitch $VLAN.vSwitch `
                        -VLANName $VLAN.VLANname `
                        -VLANID $VLAN.VLANid `
                        -Status "Skipped" `
                        -Message "vSwitch not found"

                    continue
                }

                # Check whether the port group already exists.
                $ExistingPortGroup = Get-VirtualPortGroup `
                    -VirtualSwitch $VirtualSwitch `
                    -Name $VLAN.VLANname `
                    -ErrorAction SilentlyContinue

                if ($ExistingPortGroup) {

                    if (
                        [int]$ExistingPortGroup.VLanId -eq
                        [int]$VLAN.VLANid
                    ) {

                        Write-Status "Already configured on $HostName" "SUCCESS"

                        Add-Result `
                            -VMHost $HostName `
                            -vSwitch $VLAN.vSwitch `
                            -VLANName $VLAN.VLANname `
                            -VLANID $VLAN.VLANid `
                            -Status "Exists" `
                            -Message "Port group already configured"

                    }
                    else {

                        Write-Status "VLAN mismatch on $HostName" "WARNING"

                        Add-Result `
                            -VMHost $HostName `
                            -vSwitch $VLAN.vSwitch `
                            -VLANName $VLAN.VLANname `
                            -VLANID $VLAN.VLANid `
                            -Status "Conflict" `
                            -Message "Existing VLAN ID: $($