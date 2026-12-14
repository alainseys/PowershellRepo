<#
.SYNOPSIS
    Automated VMware VM snapshot creation and cleanup.

.DESCRIPTION
    Creates daily snapshots of a VMware virtual machine using PowerCLI.

    Features:
    - Secure vCenter authentication using Windows DPAPI
    - Daily snapshot creation
    - Automatic snapshot cleanup
    - Configurable snapshot retention (default: 14 days)
    - Separate Create and Cleanup modes
    - Oldest snapshots removed first
    - Dry-run mode for testing
    - Logging and error handling
    - Compatible with Windows Task Scheduler

    Only snapshots starting with AUTO-DAILY- are managed.

    IMPORTANT:
    VMware snapshots are not backups.
    Long-running snapshots can affect VM and datastore performance.

.NOTES
    Script Name : Daily-VMSnapshot.ps1
    Version     : 1.2
    Author      : Alain Seys
    Platform    : VMware vSphere / PowerCLI
    Requires    : Windows PowerShell 5.1 or PowerShell 7
                  VMware PowerCLI

    Default retention: 14 days

    Recommended schedule:
      Daily snapshot creation: 02:00
      Daily retention cleanup: Included in creation job
      Additional cleanup job: Every 30 days

    The monthly cleanup job is optional because the daily
    creation job already performs retention cleanup.

    IMPORTANT:
    The account running the scheduled task must be the same
    Windows account that exported the encrypted credentials.

    The credential file must also remain on the same computer.

    Run the script only against a trusted vCenter server
    with a valid TLS certificate.


.PARAMETER VMName
    Name of the VMware virtual machine.

    The VM name must uniquely identify one virtual machine
    in the specified vCenter.

    Example:
        -VMName "SRV-APP01"


.PARAMETER VCenter
    Hostname or FQDN of the VMware vCenter server.

    Default:
        vcenter.domain.local


.PARAMETER RetentionDays
    Number of days snapshots are retained.

    Default:
        14

    Snapshots older than this value are removed.

    Only snapshots created with the AUTO-DAILY- prefix
    are eligible for deletion.


.PARAMETER Mode
    Determines the operation.

    Create:
        Creates a new snapshot.
        Removes expired snapshots.

    Cleanup:
        Only removes expired snapshots.
        Does not create a snapshot.

    Default:
        Create


.PARAMETER CredentialPath
    Path to the encrypted credential file.

    Default:
        C:\Scripts\VMware\credential.xml


.PARAMETER LogPath
    Directory containing log files.

    Default:
        C:\Scripts\VMware\Logs


.PARAMETER DryRun
    Simulates snapshot creation and cleanup.

    No snapshots are created or removed.

    Recommended before the first production execution.



.EXAMPLE
    STEP 1 - SECURELY STORE VCENTER CREDENTIALS

    Run the following commands using the Windows account
    that will execute the scheduled task.

    $Credential = Get-Credential

    $Credential |
        Export-Clixml -Path "C:\Scripts\VMware\credential.xml"

    The credential is encrypted using Windows DPAPI.

    It can only be decrypted by the same Windows account
    on the same computer.

    Do not copy the credential file to another computer.

    Restrict NTFS permissions on the credential file.


.EXAMPLE
    STEP 2 - TEST CREDENTIAL DECRYPTION

    $Credential = Import-Clixml `
        -Path "C:\Scripts\VMware\credential.xml"

    $Credential.UserName

    This should display the vCenter username.


.EXAMPLE
    STEP 3 - TEST WITHOUT MAKING CHANGES

    .\Daily-VMSnapshot.ps1 `
        -VMName "SRV-APP01" `
        -VCenter "vcenter.domain.local" `
        -RetentionDays 14 `
        -DryRun

    Connects to vCenter and checks the VM.

    Displays the snapshot that would be created.

    Displays expired snapshots that would be removed.

    No changes are made.


.EXAMPLE
    STEP 4 - CREATE A SNAPSHOT

    .\Daily-VMSnapshot.ps1 `
        -VMName "SRV-APP01" `
        -VCenter "vcenter.domain.local"

    Creates a snapshot.

    Automatically removes managed snapshots older
    than 14 days.


.EXAMPLE
    STEP 5 - RUN CLEANUP ONLY

    .\Daily-VMSnapshot.ps1 `
        -VMName "SRV-APP01" `
        -VCenter "vcenter.domain.local" `
        -Mode Cleanup `
        -RetentionDays 14

    Removes expired snapshots without creating a new one.


.EXAMPLE
    STEP 6 - TEST CLEANUP

    .\Daily-VMSnapshot.ps1 `
        -VMName "SRV-APP01" `
        -Mode Cleanup `
        -RetentionDays 14 `
        -DryRun

    Lists expired snapshots without deleting them.


.EXAMPLE
    STEP 7 - CONFIGURE WINDOWS TASK SCHEDULER

    Create a scheduled task with these settings:

    Name:
        VMware Daily Snapshot

    Trigger:
        Daily at 02:00

    Program:
        powershell.exe

    Arguments:
        -NoProfile -NonInteractive -File
        "C:\Scripts\VMware\Daily-VMSnapshot.ps1"
        -VMName "SRV-APP01"
        -VCenter "vcenter.domain.local"
        -RetentionDays 14
        -Mode Create

    Start in:
        C:\Scripts\VMware

    Security:
        Run whether user is logged on or not.

        Use the Windows account that created credential.xml.

    Settings:
        Do not start a new instance if already running.

    NOTE:
        Enter the arguments as one line in Task Scheduler.


.EXAMPLE
    STEP 8 - CONFIGURE MONTHLY CLEANUP

    Create another scheduled task.

    Name:
        VMware Snapshot Cleanup

    Trigger:
        Every 30 days at 03:00

    Program:
        powershell.exe

    Arguments:
        -NoProfile -NonInteractive -File
        "C:\Scripts\VMware\Daily-VMSnapshot.ps1"
        -VMName "SRV-APP01"
        -VCenter "vcenter.domain.local"
        -RetentionDays 14
        -Mode Cleanup

    This task removes expired snapshots only.

    NOTE:
        Daily cleanup is already performed by Create mode.
        The 30-day job is an additional maintenance job.


.EXAMPLE
    STEP 9 - VIEW LOG FILES

    Get-Content `
        "C:\Scripts\VMware\Logs\VM-Snapshot-$(Get-Date -Format 'yyyy-MM-dd').log"

    To monitor the current log:

    Get-Content `
        "C:\Scripts\VMware\Logs\VM-Snapshot-$(Get-Date -Format 'yyyy-MM-dd').log" `
        -Wait


.EXAMPLE
    STEP 10 - VIEW SCRIPT HELP

    Get-Help .\Daily-VMSnapshot.ps1

    Get-Help .\Daily-VMSnapshot.ps1 -Detailed

    Get-Help .\Daily-VMSnapshot.ps1 -Examples

    Get-Help .\Daily-VMSnapshot.ps1 -Full


#>
param(
    [Parameter(Mandatory)]
    [string]$VMName,

    [string]$VCenter = "vcenter.domain.local",

    [ValidateRange(1,365)]
    [int]$RetentionDays = 14,

    [ValidateSet("Create","Cleanup")]
    [string]$Mode = "Create",

    [string]$CredentialPath = "C:\Scripts\VMware\credential.xml",

    [string]$LogPath = "C:\Scripts\VMware\Logs",

    [switch]$DryRun
)

$ErrorActionPreference = "Stop"

$SnapshotPrefix = "AUTO-DAILY-"

New-Item -ItemType Directory -Path $LogPath -Force | Out-Null

$LogFile = Join-Path $LogPath (
    "VM-Snapshot-{0}.log" -f (Get-Date -Format "yyyy-MM-dd")
)

function Write-Log {
    param(
        [string]$Message,
        [string]$Level = "INFO"
    )

    $Entry = "[{0}] [{1}] {2}" -f (
        Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    ), $Level, $Message

    Write-Host $Entry

    Add-Content -Path $LogFile -Value $Entry
}

function Remove-ExpiredSnapshots {
    param(
        $VM,
        [int]$RetentionDays,
        [switch]$DryRun
    )

    $Cutoff = (Get-Date).AddDays(-$RetentionDays)

    Write-Log "Checking snapshots older than $RetentionDays days"

    $Snapshots = @(
        Get-Snapshot -VM $VM -ErrorAction Stop |
        Where-Object {
            $_.Name.StartsWith($SnapshotPrefix) -and
            $_.Created -lt $Cutoff
        } |
        Sort-Object Created
    )

    if ($Snapshots.Count -eq 0) {
        Write-Log "No expired snapshots found"
        return
    }

    foreach ($Snapshot in $Snapshots) {

        Write-Log "Expired snapshot: $($Snapshot.Name)"

        if ($DryRun) {
            Write-Log "DRY RUN: Would remove $($Snapshot.Name)"
            continue
        }

        Write-Log "Removing snapshot: $($Snapshot.Name)"

        Remove-Snapshot `
            -Snapshot $Snapshot `
            -Confirm:$false `
            -ErrorAction Stop

        Write-Log "Successfully removed $($Snapshot.Name)"
    }
}

$Connection = $null

try {

    Import-Module VMware.VimAutomation.Core -ErrorAction Stop

    if (!(Test-Path $CredentialPath)) {
        throw "Credential file not found: $CredentialPath"
    }

    $Credential = Import-Clixml -Path $CredentialPath

    Write-Log "Connecting to vCenter $VCenter"

    $Connection = Connect-VIServer `
        -Server $VCenter `
        -Credential $Credential `
        -ErrorAction Stop

    $VMs = @(
        Get-VM -Server $Connection -Name $VMName -ErrorAction Stop
    )

    if ($VMs.Count -ne 1) {
        throw "Expected exactly one VM named '$VMName'; found $($VMs.Count)."
    }

    $VM = $VMs[0]

    Write-Log "Processing VM: $($VM.Name)"
    Write-Log "Mode: $Mode"

    if ($Mode -eq "Create") {

        $SnapshotName = "$SnapshotPrefix$(Get-Date -Format 'yyyy-MM-dd_HH-mm-ss')"

        if ($DryRun) {

            Write-Log "DRY RUN: Would create $SnapshotName"

        }
        else {

            Write-Log "Creating snapshot $SnapshotName"

            New-Snapshot `
                -VM $VM `
                -Name $SnapshotName `
                -Description "Automated daily snapshot" `
                -Memory:$false `
                -Quiesce:$false `
                -Confirm:$false `
                -ErrorAction Stop | Out-Null

            Write-Log "Snapshot created successfully"
        }
    }

    Remove-ExpiredSnapshots `
        -VM $VM `
        -RetentionDays $RetentionDays `
        -DryRun:$DryRun

    Write-Log "Operation completed successfully"
}
catch {

    Write-Log "ERROR: $($_.Exception.Message)" "ERROR"

    exit 1
}
finally {

    if ($Connection) {

        Disconnect-VIServer `
            -Server $Connection `
            -Confirm:$false `
            -ErrorAction SilentlyContinue | Out-Null
    }
}
