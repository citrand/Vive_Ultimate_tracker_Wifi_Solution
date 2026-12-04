# Command-line front end: one action per run. The work is done by UtkWifiOnly.psm1; each run is
# logged to logs\app\. Steps that go together are chained in the .cmd files (start.cmd, ...).
#
#   StartService   start the service; it also points the SteamVR driver at itself and registers it
#   StopService    stop the service
#   BuildDriver    install the SteamVR driver when missing or out of date: the bundled one, or built here (-Force: always build)
#   Firewall       allow the tracker ports in Windows Firewall (needs Administrator)
#   Status, Devices, DevicesJson, DevicesTsv    the running service and its trackers
#   PowerOff, Identify                          send a command to trackers (-Target)
#   ApplyWifi, RestoreDongle, TrackerInfo       the tracker on USB (ADB)
param(
    [ValidateSet("StartService", "StopService", "BuildDriver", "Firewall", "Status", "Devices", "DevicesJson", "DevicesTsv", "PowerOff", "Identify", "ApplyWifi", "RestoreDongle", "TrackerInfo")]
    [string]$Action = "",
    # PowerOff / Identify: a tracker serial, a tracker IP, or "all".
    [string]$Target = "all",
    # Service settings (JSON; keys are the server's option names, see
    # "utk_keepalive_server.py --help"). Missing keys use the server defaults.
    # Default: configs\server.json, created empty when missing. This app never edits it.
    [string]$Config = "",

    [string]$AdbSerial = "",
    # adb.exe to use (a path, or a command name on PATH). Default: "adb" from PATH.
    [string]$Adb = "",
    [string]$Ssid = "",
    # Not passed: keep the password saved on the tracker (same SSID only). "": open network.
    [string]$Password = "",
    [string]$ServerIp = "Auto",
    [int]$PosePort = 0,
    [string]$CountryCode = "CN",
    [string]$Frequency = "0",
    [string]$Proto = "udp",
    # ApplyWifi: persist.horusd.wifi.only.mode (1 = WiFi-only).
    [string]$Mode = "1",
    # ApplyWifi: also write the official UDP props (always done for -Proto udp).
    [switch]$OfficialUdpProps,
    # RestoreDongle: keep SSID, password, IP and port on the tracker.
    [switch]$KeepWifiOnlyEndpoint,
    # RestoreDongle: reboot the tracker afterwards.
    [switch]$RestartDevice,

    [string]$Python = "",
    [switch]$StopViveTrackerServer,
    # Detailed service and driver diagnostics (bigger logs, unpaced JSON pose output).
    [switch]$DebugLog,
    # BuildDriver: build here even when the installed or bundled driver would do.
    [switch]$Force,
    # Keep the console open after a failure (for windows that would otherwise close at once).
    [switch]$PauseOnError
)

$ErrorActionPreference = "Stop"

if (-not $Action) {
    Write-Host "Pass -Action <name>. Actions:" -ForegroundColor Red
    Get-Content -LiteralPath $PSCommandPath -TotalCount 10 | Select-Object -Skip 3 | ForEach-Object { $_ -replace '^#', '' } | Write-Host
    exit 2
}

Import-Module (Join-Path $PSScriptRoot "UtkWifiOnly\UtkWifiOnly.psm1") -Force -DisableNameChecking

Set-UtkOptions `
    -Config $Config `
    -Python $Python `
    -Adb $Adb `
    -StopViveTrackerServer:$StopViveTrackerServer `
    -DebugLog:$DebugLog

$wifiArgs = @{
    AdbSerial = $AdbSerial
    Ssid = $Ssid
    ServerIp = $ServerIp
    PosePort = $PosePort
    CountryCode = $CountryCode
    Frequency = $Frequency
    Proto = $Proto
    Mode = $Mode
    OfficialUdpProps = $OfficialUdpProps
}
$writesWifi = $Action -eq "ApplyWifi"
# -Password left out keeps the tracker's saved password; -Password "" means an open network.
$passwordGiven = $PSBoundParameters.ContainsKey("Password")

# Double-clicked (flash_wifi.cmd) without -Ssid: ask in the console instead of failing.
if ($writesWifi -and -not $Ssid -and -not [Console]::IsInputRedirected) {
    $Ssid = Read-Host "WiFi SSID the tracker should join"
    $secure = Read-Host "WiFi password (Enter: keep the one saved on the tracker)" -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        $typed = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
    if ($typed) {
        $Password = $typed
        $passwordGiven = $true
    }
    $wifiArgs.Ssid = $Ssid
}
if ($passwordGiven) {
    $wifiArgs.Password = $Password
}

# Recorded at the top of the run log; the WiFi password is never written.
$context = [ordered]@{
    Action = $Action
    Config = (Get-UtkOptions).Config
}
if ($Action -in @("PowerOff", "Identify")) { $context.Target = $Target }
if ($Action -in @("ApplyWifi", "RestoreDongle", "TrackerInfo")) {
    $context.AdbSerial = if ($AdbSerial) { $AdbSerial } else { "(auto)" }
    $context.Adb = if ($Adb) { $Adb } else { "(PATH)" }
}
if ($Action -eq "RestoreDongle") {
    if ($KeepWifiOnlyEndpoint) { $context.KeepWifiOnlyEndpoint = $true }
    if ($RestartDevice) { $context.RestartDevice = $true }
}
if ($writesWifi) {
    $context.Ssid = $Ssid
    $context.ServerIp = $ServerIp
    $context.Password = if (-not $passwordGiven) { "(keep saved)" } elseif ($Password) { "(set)" } else { "(empty)" }
}
foreach ($name in @("StopViveTrackerServer", "DebugLog", "Force")) {
    if ((Get-Variable -Name $name -ValueOnly)) { $context[$name] = $true }
}

try {
    Invoke-UtkOperation -Name $Action -Context $context -Secrets @($Password) -ScriptBlock {
        switch ($Action) {
            "StartService" {
                Start-UtkService
            }
            "StopService" {
                Stop-UtkService
            }
            "BuildDriver" {
                Build-UtkSteamVRDriver -Force:$Force
            }
            "Firewall" {
                Install-UtkFirewallRule
            }
            "Status" {
                Show-UtkStatus
            }
            "Devices" {
                Show-UtkTrackerDevices
            }
            "PowerOff" {
                [void](Send-UtkTrackerCommand -Command "power-off" -Target $Target)
            }
            "Identify" {
                [void](Send-UtkTrackerCommand -Command "identify" -Target $Target)
            }
            "DevicesJson" {
                @(Get-UtkTrackerDevices) | ConvertTo-Json -Depth 5
            }
            "DevicesTsv" {
                $columns = @("IP", "PeerPort", "TcpPort", "State", "TrackerSN", "Battery", "DeviceSN", "Firmware", "LastPoseAgeMs", "PoseStatus")
                $columns -join "`t"
                foreach ($row in @(Get-UtkTrackerDevices)) {
                    $values = foreach ($column in $columns) {
                        $text = "$($row.$column)"
                        $text.Replace("`t", " ").Replace("`r", " ").Replace("`n", " ")
                    }
                    $values -join "`t"
                }
            }
            "ApplyWifi" {
                Set-UtkTrackerWifiOnly @wifiArgs
            }
            "RestoreDongle" {
                Restore-UtkTrackerDongleMode -AdbSerial $AdbSerial -KeepWifiOnlyEndpoint:$KeepWifiOnlyEndpoint -RestartDevice:$RestartDevice
            }
            "TrackerInfo" {
                # Read only: the tracker on USB (ADB).
                Show-UtkTrackerInfo -AdbSerial $AdbSerial
            }
        }
    }
} catch {
    # One readable line instead of a script stack trace; the details are in the run log.
    Write-Host $_.Exception.Message -ForegroundColor Red
    Write-Host "Log: $(Get-UtkLastLogPath)"
    if ($PauseOnError) {
        [void](Read-Host "Press Enter to close")
    }
    exit 1
}
exit 0
