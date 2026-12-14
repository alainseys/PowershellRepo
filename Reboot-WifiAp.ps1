<#
.SYNOPSIS
    Securely restart access points using SSH.

.DESCRIPTION
    Reads access point IP addresses from a CSV file and
    executes a reboot command using the Posh-SSH module.

    Features:
    - Secure credential storage using Windows DPAPI
    - CSV-based access point inventory
    - SSH host key validation
    - Report-only mode
    - Explicit execution switch
    - Configurable reboot command
    - Connection timeout
    - Logging
    - CSV execution report
    - Progress information
    - Error handling
    - Automatic SSH session cleanup

    IMPORTANT:
    Rebooting access points will interrupt wireless connectivity.

    Always test against a single access point before
    executing against the complete inventory.

.NOTES
    Script      : Restart-AccessPoints.ps1
    Version     : 2.0
    Author      : Alain Seys
    Requires    : PowerShell 5.1 or PowerShell 7
                  Posh-SSH module

    Default directory:
        C:\Scripts\reboot accesspoints

    Exit codes:
        0 = Completed successfully
        1 = One or more devices failed
        2 = Configuration or initialization error

    SECURITY:
    Credentials are encrypted using Export-Clixml.

    On Windows, encrypted credentials are tied to the
    Windows account and computer used to create them.

    SSH host keys must be trusted before execution.

.PARAMETER CsvPath
    Path to the CSV inventory.

    Default:
        C:\Scripts\reboot accesspoints\aplist.csv

.PARAMETER CredentialPath
    Path to encrypted SSH credentials.

.PARAMETER LogPath
    Directory where log files and reports are stored.

.PARAMETER SSHPort
    SSH port.

    Default: 22

.PARAMETER ConnectionTimeout
    SSH connection timeout in seconds.

    Default: 15

.PARAMETER RebootCommand
    Command used to restart an access point.

    Default: reboot

    IMPORTANT:
    The command depends on the access point vendor.

.PARAMETER ReportOnly
    Tests SSH connectivity without rebooting devices.

.PARAMETER Execute
    Explicitly enables access point rebooting.

    Without -Execute, no reboot commands are sent.

.PARAMETER DelaySeconds
    Delay between processing access points.

    Default: 5 seconds.

.EXAMPLE
    Display full documentation:

    Get-Help .\Restart-AccessPoints.ps1 -Full

.EXAMPLE
    Test SSH connectivity:

    .\Restart-AccessPoints.ps1 -ReportOnly

.EXAMPLE
    Execute access point reboot:

    .\Restart-AccessPoints.ps1 -Execute

.EXAMPLE
    Reboot with a 10-second delay:

    .\Restart-AccessPoints.ps1 `
        -Execute `
        -DelaySeconds 10

.EXAMPLE
    Use a custom CSV inventory:

    .\Restart-AccessPoints.ps1 `
        -CsvPath "C:\Temp\accesspoints.csv" `
        -ReportOnly

.EXAMPLE
    Use a custom reboot command:

    .\Restart-AccessPoints.ps1 `
        -Execute `
        -RebootCommand "reload"

.EXAMPLE
    Create encrypted credentials:

    Get-Credential |
        Export-Clixml `
            -Path "C:\Scripts\reboot accesspoints\apcred.xml"

    Run this command using the same Windows account
    that will execute the script.

.EXAMPLE
    Example CSV file:

    IP;Name
    192.168.1.10;AP-FLOOR1
    192.168.1.11;AP-FLOOR2
    192.168.1.12;AP-FLOOR3

    The IP column is mandatory.
    The Name column is optional.

#>

[CmdletBinding()]
param(

    [string]$CsvPath =
        "C:\Scripts\reboot accesspoints\aplist.csv",

    [string]$CredentialPath =
        "C:\Scripts\reboot accesspoints\apcred.xml",

    [string]$LogPath =
        "C:\Scripts\reboot accesspoints\Logs",

    [ValidateRange(1,65535)]
    [int]$SSHPort = 22,

    [ValidateRange(1,300)]
    [int]$ConnectionTimeout = 15,

    [string]$RebootCommand = "reboot",

    [ValidateRange(0,3600)]
    [int]$DelaySeconds = 5,

    [switch]$ReportOnly,

    [switch]$Execute

)

$ErrorActionPreference = "Stop"

# ============================================================
# CONFIGURATION
# ============================================================

$ScriptVersion = "2.0"

$RunId = Get-Date -Format "yyyyMMdd-HHmmss"

$LogFile = Join-Path $LogPath "AP-Reboot-$RunId.log"

$ReportFile = Join-Path $LogPath "AP-Reboot-$RunId.csv"

$Results = [System.Collections.Generic.List[object]]::new()

$SuccessfulReboots = 0
$FailedReboots = 0
$SkippedDevices = 0

$ExitCode = 0


# ============================================================
# LOGGING
# ============================================================

function Write-Log {

    param(
        [string]$Message,

        [ValidateSet("INFO","SUCCESS","WARNING","ERROR")]
        [string]$Level = "INFO"
    )

    $Timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

    $Entry = "[$Timestamp] [$Level] $Message"

    switch ($Level) {

        "SUCCESS" {
            Write-Host $Entry -ForegroundColor Green
        }

        "WARNING" {
            Write-Host $Entry -ForegroundColor Yellow
        }

        "ERROR" {
            Write-Host $Entry -ForegroundColor Red
        }

        default {
            Write-Host $Entry -ForegroundColor Cyan
        }

    }

    Add-Content -Path $LogFile -Value $Entry

}


# ============================================================
# VALIDATION
# ============================================================

function Test-Configuration {

    Write-Log "Validating configuration"

    if ($Execute -and $ReportOnly) {
        throw "Use either -Execute or -ReportOnly, not both."
    }

    if (-not (Test-Path -LiteralPath $CsvPath -PathType Leaf)) {
        throw "CSV inventory not found: $CsvPath"
    }

    if (-not (Test-Path -LiteralPath $CredentialPath -PathType Leaf)) {
        throw "Credential file not found: $CredentialPath"
    }

    if ([string]::IsNullOrWhiteSpace($RebootCommand)) {
        throw "RebootCommand cannot be empty."
    }

    if (-not (Get-Module -ListAvailable -Name Posh-SSH)) {
        throw "Posh-SSH module is not installed."
    }

    Write-Log "Configuration validation successful" "SUCCESS"

}


# ============================================================
# CSV INVENTORY
# ============================================================

function Get-AccessPointInventory {

    Write-Log "Importing access point inventory"

    $Inventory = @(Import-Csv `
        -LiteralPath $CsvPath `
        -Delimiter ';')

    if ($Inventory.Count -eq 0) {
        throw "CSV inventory is empty."
    }

    if (-not ($Inventory[0].PSObject.Properties.Name -contains "IP")) {
        throw "CSV inventory must contain an IP column."
    }

    $AccessPoints = @(
        $Inventory | Where-Object {
            -not [string]::IsNullOrWhiteSpace($_.IP)
        }
    )

    if ($AccessPoints.Count -eq 0) {
        throw "No valid access point entries found."
    }

    Write-Log "Loaded $($AccessPoints.Count) access points"

    return $AccessPoints

}


# ============================================================
# PROCESS ACCESS POINT
# ============================================================

function Invoke-AccessPointReboot {

    param(
        [Parameter(Mandatory)]
        $AccessPoint,

        [Parameter(Mandatory)]
        [PSCredential]$Credential
    )

    $IP = $AccessPoint.IP.Trim()

    $Name = if ($AccessPoint.Name) {
        $AccessPoint.Name
    }
    else {
        $IP
    }

    $Session = $null

    $StartTime = Get-Date

    $Status = "FAILED"
    $Message = ""

    try {

        Write-Log "Connecting to $Name ($IP)"

        # Unknown host keys are not automatically accepted.
        # Trusted keys must already be registered in Posh-SSH.

        $Session = New-SSHSession `
            -ComputerName $IP `
            -Port $SSHPort `
            -Credential $Credential `
            -ConnectionTimeout $ConnectionTimeout `
            -ErrorAction Stop

        if (-not $Session.Connected) {
            throw "SSH session was not connected."
        }

        Write-Log "SSH connection established: $IP" "SUCCESS"

        if (-not $Execute) {

            $Status = "CONNECTED"

            $Message = "SSH connectivity successful. No reboot executed."

            Write-Log $Message "SUCCESS"

        }
        else {

            Write-Log "Sending reboot command to $IP"

            $CommandResult = Invoke-SSHCommand `
                -SessionId $Session.SessionId `
                -Command $RebootCommand `
                -ErrorAction Stop

            if ($CommandResult.Error) {

                $ErrorText = $CommandResult.Error -join " "

                throw "SSH command error: $ErrorText"

            }

            $Status = "COMMAND_SENT"

            $Message = "Reboot command submitted successfully."

            Write-Log "$IP : $Message" "SUCCESS"

        }

    }
    catch {

        $Status = "FAILED"

        $Message = $_.Exception.Message

        Write-Log "$IP : $Message" "ERROR"

    }
    finally {

        if ($null -ne $Session) {

            try {

                Remove-SSHSession `
                    -SessionId $Session.SessionId `
                    -ErrorAction Stop | Out-Null

            }
            catch {

                Write-Log (
                    "Unable to close SSH session for {0}: {1}" -f
                    $IP, $_.Exception.Message
                ) "WARNING"

            }

        }

    }

    $EndTime = Get-Date

    $Duration = [math]::Round(
        ($EndTime - $StartTime).TotalSeconds,
        2
    )

    return [PSCustomObject]@{

        Timestamp       = $StartTime.ToString("yyyy-MM-dd HH:mm:ss")
        Name            = $Name
        IP              = $IP
        Status          = $Status
        DurationSeconds = $Duration
        Message         = $Message

    }

}


# ============================================================
# MAIN EXECUTION
# ============================================================

try {

    New-Item `
        -ItemType Directory `
        -Path $LogPath `
        -Force | Out-Null

    Write-Log "================================================"
    Write-Log "Access Point Reboot Automation"
    Write-Log "Version: $ScriptVersion"
    Write-Log "Run ID : $RunId"
    Write-Log "================================================"

    # Default to safe report-only behavior.

    if (-not $Execute) {
        $ReportOnly = $true
    }

    $Mode = if ($Execute) {
        "EXECUTION"
    }
    else {
        "REPORT ONLY"
    }

    Write-Log "Execution mode: $Mode"

    Test-Configuration

    Import-Module Posh-SSH -ErrorAction Stop

    $Credential = Import-Clixml `
        -LiteralPath $CredentialPath

    if ($Credential -isnot [PSCredential]) {
        throw "Credential file does not contain a valid PSCredential."
    }

    $AccessPoints = @(Get-AccessPointInventory)

    $TotalDevices = $AccessPoints.Count

    Write-Log "Total devices: $TotalDevices"

    $CurrentDevice = 0

    foreach ($AP in $AccessPoints) {

        $CurrentDevice++

        $PercentComplete = [int](
            ($CurrentDevice / $TotalDevices) * 100
        )

        Write-Progress `
            -Activity "Processing Access Points" `
            -Status "$CurrentDevice of $TotalDevices" `
            -PercentComplete $PercentComplete

        $Result = Invoke-AccessPointReboot `
            -AccessPoint $AP `
            -Credential $Credential

        $Results.Add($Result)

        switch ($Result.Status) {

            "COMMAND_SENT" {
                $SuccessfulReboots++
            }

            "CONNECTED" {
                $SkippedDevices++
            }

            default {
                $FailedReboots++
            }

        }

        # Delay only between devices, never after the last one.
        if (
            $Execute -and
            $CurrentDevice -lt $TotalDevices -and
            $DelaySeconds -gt 0
        ) {

            Write-Log "Waiting $DelaySeconds seconds"

            Start-Sleep -Seconds $DelaySeconds

        }

    }

    Write-Progress `
        -Activity "Processing Access Points" `
        -Completed

}
catch {

    $ExitCode = 2

    if (Test-Path -LiteralPath $LogFile) {

        Write-Log $_.Exception.Message "ERROR"

    }
    else {

        Write-Error $_.Exception.Message

    }

}
finally {

    # ========================================================
    # EXPORT REPORT
    # ========================================================

    if ($Results.Count -gt 0) {

        try {

            $Results |
                Export-Csv `
                    -LiteralPath $ReportFile `
                    -NoTypeInformation `
                    -Delimiter ';' `
                    -Encoding UTF8

            Write-Log "CSV report saved: $ReportFile"

        }
        catch {

            $ExitCode = 2

            Write-Warning "Unable to export CSV report: $($_.Exception.Message)"

        }

    }

    # ========================================================
    # SUMMARY
    # ========================================================

    if (Test-Path -LiteralPath $LogFile) {

        Write-Log "================================================"
        Write-Log "EXECUTION SUMMARY"
        Write-Log "================================================"

        Write-Log "Total devices        : $($Results.Count)"
        Write-Log "Commands submitted   : $SuccessfulReboots"
        Write-Log "Connectivity verified: $SkippedDevices"
        Write-Log "Failed devices       : $FailedReboots"

        Write-Log "Log file             : $LogFile"
        Write-Log "Report file          : $ReportFile"

        Write-Log "Run completed: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"

        Write-Log "================================================"

    }

    if ($FailedReboots -gt 0 -and $ExitCode -eq 0) {
        $ExitCode = 1
    }

}

exit $ExitCode
