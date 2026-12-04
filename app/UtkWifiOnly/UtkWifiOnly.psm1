# UTK WiFi-only: everything the CLI (UTK-WiFiOnly-App.ps1) and the GUI do, as functions.
#
# Front ends only collect input and show results:
#   Import-Module .\UtkWifiOnly
#   Set-UtkOptions -Config ... -DebugLog:$false ...
#   Invoke-UtkOperation -Name "Status" -ScriptBlock { Show-UtkStatus }
#
# Messages go through Write-UtkLog: into the current operation's log file under logs\app\
# and to a sink (the console by default; Set-UtkLogSink lets the GUI show them instead).
#
# The functions live in one file per area; they share this module's state.
#   Options.ps1   Set-UtkOptions and the paths everything uses
#   Logging.ps1   operation logs, the display sink, secret masking, running programs
#   Api.ps1       the running service's HTTP API
#   Service.ps1   service settings, start, stop, status
#   Driver.ps1    firewall rule, SteamVR driver build (the service registers the driver)
#   Tracker.ps1   tracker over ADB: write WiFi-only settings, restore dongle mode, show state

$ErrorActionPreference = "Stop"

# app\UtkWifiOnly -> repository root
$script:RootDir = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$script:Options = $null
$script:ServerSettings = $null

foreach ($part in @("Options", "Logging", "Api", "Service", "Driver", "Tracker")) {
    . (Join-Path $PSScriptRoot "$part.ps1")
}

Export-ModuleMember -Function @(
    "Set-UtkOptions", "Get-UtkOptions",
    "Set-UtkLogSink", "Write-UtkLog", "Write-UtkTable", "Invoke-UtkNative", "Invoke-UtkOperation", "Get-UtkLastLogPath",
    "Get-UtkServerSettings", "Get-UtkPortList",
    "Get-UtkApiEndpoint", "Invoke-UtkApi", "Get-UtkServiceStatus", "Get-UtkTrackerDevices", "Send-UtkTrackerCommand",
    "Get-UtkServiceProcess", "Show-UtkStatus", "Show-UtkTrackerDevices", "Start-UtkService", "Stop-UtkService",
    "Install-UtkFirewallRule", "Build-UtkSteamVRDriver",
    "Set-UtkTrackerWifiOnly", "Restore-UtkTrackerDongleMode", "Show-UtkTrackerInfo"
)
