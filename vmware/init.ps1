#Requires -Version 7.0

<#
.SYNOPSIS
    Initializes the portable VMware PowerCLI environment.
#>

$ErrorActionPreference = "Stop"

# Location of portable VMware modules
$ModulePath = Join-Path $PSScriptRoot "Modules\vmware"

if (-not (Test-Path $ModulePath)) {
    throw "VMware module directory not found: $ModulePath"
}

# Add portable modules to PowerShell module search path
$CurrentPaths = $env:PSModulePath -split [IO.Path]::PathSeparator

if ($ModulePath -notin $CurrentPaths) {

    $env:PSModulePath = $ModulePath +
        [IO.Path]::PathSeparator +
        $env:PSModulePath
}

# Import VMware PowerCLI
try {

    Import-Module VMware.VimAutomation.Core -ErrorAction Stop

    Write-Host "[SUCCESS] VMware PowerCLI initialized." -ForegroundColor Green

}
catch {

    Write-Host "[ERROR] Failed to initialize VMware PowerCLI." -ForegroundColor Red

    throw
}