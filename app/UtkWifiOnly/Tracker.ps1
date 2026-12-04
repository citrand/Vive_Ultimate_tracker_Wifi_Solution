# Tracker settings over ADB (USB): write the WiFi-only settings, or restore official dongle mode.
#
# Every adb call is checked: a failed call stops the operation, and the written properties are
# read back and compared, so a half-written tracker is reported instead of "finished".

# Interfaces that are never the network a tracker joins.
$script:VirtualInterfacePattern = 'vEthernet|WSL|Hyper-V|VirtualBox|VMware|Loopback|Bluetooth|Tailscale|ZeroTier|TAP-|Npcap'

function Get-UtkLocalIPv4 {
    @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -and $_.IPAddress -notlike "169.254.*" -and $_.IPAddress -notlike "127.*" })
}

function Resolve-UtkServerIp {
    <#
    .SYNOPSIS
    The address of this PC that the tracker connects back to, with the reason it was chosen.
    "Auto" tries, in order: this PC on the same WiFi (SSID), Windows Mobile Hotspot, then the
    one network with a default route. Anything ambiguous stops with the candidates listed.
    #>
    param(
        [string]$ServerIp = "Auto",
        [string]$Ssid = ""
    )
    $ips = Get-UtkLocalIPv4

    if ($ServerIp -and $ServerIp -ne "Auto") {
        $address = $ips | Where-Object { $_.IPAddress -eq $ServerIp } | Select-Object -First 1
        if (-not $address) {
            if ($ServerIp -like "192.168.137.*") {
                throw "PC hotspot IP $ServerIp is not active. Turn on Windows Mobile Hotspot named '$Ssid' first, then try again."
            }
            throw "ServerIp $ServerIp is not an address of this PC. Connect the PC to the tracker's network, or pass this PC's current IP with -ServerIp."
        }
        return [pscustomobject]@{ Ip = $ServerIp; Reason = "given ($($address.InterfaceAlias))"; Warning = $null }
    }

    # 1. This PC is on the same WiFi: the tracker will be on that network too.
    if ($Ssid) {
        $pattern = '^' + [regex]::Escape($Ssid) + '( \d+)?$'
        $profiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $pattern })
        foreach ($profile in $profiles) {
            $address = $ips | Where-Object { $_.InterfaceIndex -eq $profile.InterfaceIndex } | Select-Object -First 1
            if ($address) {
                return [pscustomobject]@{ Ip = $address.IPAddress; Reason = "this PC is on '$Ssid' ($($address.InterfaceAlias))"; Warning = $null }
            }
        }
    }

    # 2. Windows Mobile Hotspot: the tracker joins this PC directly.
    $hotspot = $ips | Where-Object { $_.IPAddress -like "192.168.137.*" } |
        Sort-Object { $_.IPAddress -ne "192.168.137.1" } | Select-Object -First 1
    if ($hotspot) {
        return [pscustomobject]@{ Ip = $hotspot.IPAddress; Reason = "Mobile Hotspot ($($hotspot.InterfaceAlias))"; Warning = $null }
    }

    # 3. The one network this PC reaches the outside through (wired LAN to the router, usually).
    $routeIndexes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty ifIndex -Unique)
    $candidates = @($ips | Where-Object {
            $routeIndexes -contains $_.InterfaceIndex -and $_.InterfaceAlias -notmatch $script:VirtualInterfacePattern
        } | Sort-Object IPAddress -Unique)
    if ($candidates.Count -eq 1) {
        $address = $candidates[0]
        $ssidText = if ($Ssid) { "'$Ssid'" } else { "the tracker's WiFi" }
        return [pscustomobject]@{
            Ip = $address.IPAddress
            Reason = "default route ($($address.InterfaceAlias))"
            Warning = "This PC is not on $ssidText itself. The tracker can reach $($address.IPAddress) only if $ssidText is the same network as '$($address.InterfaceAlias)' (the same router). Otherwise pass -ServerIp."
        }
    }
    if ($candidates.Count -gt 1) {
        $list = ($candidates | ForEach-Object { "$($_.IPAddress) ($($_.InterfaceAlias))" }) -join ", "
        throw "Could not choose the server IP: several networks have a default route: $list. Pass -ServerIp with the one on the same network as '$Ssid'."
    }
    throw "Could not choose the server IP: this PC is not on '$Ssid', Mobile Hotspot is off, and no network has a default route. Pass -ServerIp <this PC's IP on the tracker's network>."
}

function Resolve-UtkAdb {
    # The adb executable: the -Adb option (a path, or a command name on PATH), else "adb".
    $o = Get-UtkOptions
    $adb = if ($o.Adb) { $o.Adb } else { "adb" }
    $command = Get-Command $adb -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $command) {
        if ($o.Adb) {
            throw "adb not found: $adb. Check the -Adb path."
        }
        throw "adb was not found on PATH. Install Android platform-tools, or pass -Adb <path to adb.exe>."
    }
    return $command.Source
}

function Get-UtkAdbDevices {
    # Devices adb sees, as serial and state ("device", "unauthorized", "offline", ...).
    $lines = New-Object System.Collections.Generic.List[string]
    $exitCode = Invoke-UtkNative -FilePath (Resolve-UtkAdb) -ArgumentList @("devices") -Quiet -Capture $lines
    if ($exitCode -ne 0) {
        throw "'adb devices' failed (exit code $exitCode). See the log for adb's output."
    }
    foreach ($line in $lines) {
        if ($line -match '^(\S+)\s+(device|unauthorized|offline|recovery|sideload|bootloader|no permissions.*)$') {
            [pscustomobject]@{ Serial = $matches[1]; State = $matches[2] }
        }
    }
}

function Resolve-UtkAdbSerial {
    # The tracker to work on: the given serial if it is connected, else the only connected device.
    param([string]$AdbSerial = "")
    $devices = @(Get-UtkAdbDevices)
    $ready = @($devices | Where-Object { $_.State -eq "device" })

    if ($AdbSerial) {
        $match = $devices | Where-Object { $_.Serial -eq $AdbSerial } | Select-Object -First 1
        if (-not $match) {
            throw "ADB device $AdbSerial is not connected. Connect the tracker over USB and check 'adb devices'."
        }
        if ($match.State -ne "device") {
            throw "ADB device $AdbSerial is '$($match.State)'. Allow USB debugging on the device (or reconnect it), then try again."
        }
        return $AdbSerial
    }

    if ($ready.Count -eq 1) {
        return $ready[0].Serial
    }
    if ($ready.Count -gt 1) {
        throw "Multiple ADB devices are connected: $(($ready | ForEach-Object Serial) -join ', '). Rerun with -AdbSerial <serial>."
    }
    $notReady = @($devices | Where-Object { $_.State -ne "device" })
    if ($notReady.Count -gt 0) {
        throw "ADB device $(($notReady | ForEach-Object { "$($_.Serial) ($($_.State))" }) -join ', ') is not ready. Allow USB debugging on the device (or reconnect it), then try again."
    }
    throw "No ADB device is connected. Connect the tracker over USB and confirm it appears in 'adb devices'."
}

function Resolve-UtkPosePort {
    param([int]$PosePort = 0)
    if ($PosePort -gt 0) {
        return $PosePort
    }
    $firstPort = Get-UtkPortList | Select-Object -First 1
    if (-not $firstPort) {
        return 9005
    }
    return [int]$firstPort
}

# Tracker properties written for WiFi-only mode (values filled in by Set-UtkTrackerWifiOnly).
$script:WifiOnlyProps = @(
    "persist.vbp.host_name",
    "persist.horusd.wifi.only.cc",
    "persist.horusd.wifi.only.freq",
    "persist.horusd.wifi.only.ssid",
    "persist.horusd.wifi.only.pw",
    "persist.horusd.wifi.only.passwd",
    "persist.horusd.wifi.only.ip",
    "persist.horusd.wifi.only.port",
    "persist.horusd.wifi.only.proto",
    "persist.horusd.wifi.only.mode",
    "persist.wifi.only.proto",
    "persist.horusd.timeout.recover",
    "persist.tracking.mode.wifipose",
    "persist.tracking.mode.6dof",
    "persist.lambda.tstatic.stby",
    "persist.lambda.lost.stby"
)

function Get-UtkAdbPrefix {
    param([string]$AdbSerial = "")
    if ($AdbSerial) {
        return @("-s", $AdbSerial)
    }
    return @()
}

function ConvertTo-UtkShellLiteral {
    # A value as one single-quoted word for the device shell.
    param([string]$Value)
    return "'" + $Value.Replace("'", "'\''") + "'"
}

function Invoke-UtkAdbShell {
    <#
    .SYNOPSIS
    One "adb shell" command; its output goes through the log (WiFi passwords masked).
    Throws when adb fails, naming Step (never the command, which may hold a password).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$AdbSerial,
        [Parameter(Mandatory = $true)][string]$Command,
        [Parameter(Mandatory = $true)][string]$Step,
        [switch]$Quiet,
        [System.Collections.Generic.List[string]]$Capture = $null
    )
    # The leading "ls" is a harmless first command: this device's adbd sometimes closes the
    # shell before the first command otherwise ("error: closed").
    $shellCommand = "ls -l /sdcard/ >/dev/null; $Command"
    if ($PSVersionTable.PSVersion.Major -lt 7) {
        # Windows PowerShell passes '"' to programs unescaped, so adb would lose it (and
        # anything after it in a password). Escape it the way adb's argument parsing expects.
        $shellCommand = [regex]::Replace($shellCommand, '(\\*)"', { param($m) $m.Groups[1].Value * 2 + '\"' })
    }
    $exitCode = Invoke-UtkNative -FilePath (Resolve-UtkAdb) -Quiet:$Quiet -Capture $Capture `
        -ArgumentList ((Get-UtkAdbPrefix -AdbSerial $AdbSerial) + @("shell", $shellCommand))
    if ($exitCode -ne 0) {
        throw "adb failed while $Step (exit code $exitCode). Check the USB connection and 'adb devices', then run this again."
    }
}

function Get-UtkTrackerProps {
    # Reads properties from the tracker (logged, passwords masked). Returns name -> value.
    param(
        [Parameter(Mandatory = $true)][string]$AdbSerial,
        [Parameter(Mandatory = $true)][string[]]$Names,
        [string]$Step = "reading the tracker properties",
        [switch]$Quiet
    )
    $lines = New-Object System.Collections.Generic.List[string]
    $command = ($Names | ForEach-Object { "echo $_=`$(getprop $_)" }) -join "; "
    Invoke-UtkAdbShell -AdbSerial $AdbSerial -Command $command -Step $Step -Quiet:$Quiet -Capture $lines
    $values = @{}
    foreach ($line in $lines) {
        $index = $line.IndexOf("=")
        if ($index -gt 0) {
            $values[$line.Substring(0, $index)] = $line.Substring($index + 1)
        }
    }
    return $values
}

function Set-UtkTrackerProps {
    # Writes properties one setprop at a time, then reads them back and compares.
    param(
        [Parameter(Mandatory = $true)][string]$AdbSerial,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Props
    )
    foreach ($entry in $Props.GetEnumerator()) {
        Write-UtkLog "$($entry.Key)=$($entry.Value)"
        Invoke-UtkAdbShell -AdbSerial $AdbSerial -Step "writing $($entry.Key)" `
            -Command "setprop $($entry.Key) $(ConvertTo-UtkShellLiteral ([string]$entry.Value))"
    }
}

function Assert-UtkTrackerProps {
    # Reads the properties back; any that differ from what was written stop the operation.
    param(
        [Parameter(Mandatory = $true)][string]$AdbSerial,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Expected,
        [switch]$Quiet
    )
    $actual = Get-UtkTrackerProps -AdbSerial $AdbSerial -Names @($Expected.Keys) -Step "reading back the written properties" -Quiet:$Quiet
    $wrong = @(foreach ($entry in $Expected.GetEnumerator()) {
            if ($actual[$entry.Key] -cne [string]$entry.Value) { $entry.Key }
        })
    if ($wrong.Count -gt 0) {
        throw "The tracker did not keep these settings: $($wrong -join ', '). Check the USB connection and run this again."
    }
    Write-UtkLog -Level Detail "Read back $($Expected.Count) properties: all match."
}

function Show-UtkTrackerInfo {
    <#
    .SYNOPSIS
    What the tracker connected over ADB (USB) is set to and doing, read only: mode and WiFi-only
    settings, services, power state, WiFi link, battery, and recent connection events.
    Everything adb printed goes into the log file; the console gets the summary.
    #>
    param([string]$AdbSerial = "")
    $serial = Resolve-UtkAdbSerial -AdbSerial $AdbSerial
    $propNames = @($script:WifiOnlyProps) + @(
        "horusd.device_sn", "horusd.pcb_sn", "horusd.rom.version", "horusd.tracking.host.ip",
        "init.svc.horusd", "init.svc.wifid")
    $eventPattern = 'HORUS_CMD_POWER|CTRL-EVENT-(CONNECTED|DISCONNECTED|SSID-TEMP-DISABLED|ASSOC-REJECT)|WRONG_KEY|pose_sock_onoff|tcp_sock'
    $command = @(
        "echo @@props"
        ($propNames | ForEach-Object { "echo $_=`$(getprop $_)" })
        "echo @@battery; cat /sys/class/power_supply/battery/capacity /sys/class/power_supply/battery/status 2>/dev/null"
        "echo @@uptime; uptime"
        "echo @@ip; ip -4 addr show wlan0 2>/dev/null | grep inet"
        "echo @@log; logcat -d 2>/dev/null | grep -E '$eventPattern' | tail -n 40"
    ) -join "; "
    $lines = New-Object System.Collections.Generic.List[string]
    Invoke-UtkAdbShell -AdbSerial $serial -Command $command -Step "reading the tracker state" -Quiet -Capture $lines

    $sections = @{}
    $current = $null
    foreach ($line in $lines) {
        if ($line -match '^@@(\w+)$') {
            $current = $matches[1]
            $sections[$current] = New-Object System.Collections.Generic.List[string]
        } elseif ($current -and $line.Trim()) {
            $sections[$current].Add($line.TrimEnd())
        }
    }
    $props = @{}
    foreach ($line in @($sections["props"])) {
        $index = $line.IndexOf("=")
        if ($index -gt 0) { $props[$line.Substring(0, $index)] = $line.Substring($index + 1) }
    }
    $events = @($sections["log"])
    $lastEvent = {
        param([string]$Pattern)
        $events | Where-Object { $_ -match $Pattern } | Select-Object -Last 1
    }
    $eventTime = {
        param([string]$Line)
        if ($Line -match '^(\d\d-\d\d \d\d:\d\d:\d\d)') { $matches[1] } else { "?" }
    }

    Write-UtkLog -Level Section "Tracker (ADB $serial)"
    Write-UtkLog "Serial:     $($props['horusd.device_sn'])  (PCB $($props['horusd.pcb_sn']))"
    Write-UtkLog "ROM:        $($props['horusd.rom.version'])"
    $battery = @($sections["battery"])
    if ($battery.Count -gt 0) {
        Write-UtkLog "Battery:    $($battery[0])% $(if ($battery.Count -gt 1) { "($($battery[1]))" })"
    }
    if (@($sections["uptime"]).Count -gt 0 -and $sections["uptime"][0] -match 'up\s+([^,]+(,\s*\d+:\d+)?)') {
        Write-UtkLog "Uptime:     $($matches[1].Trim())"
    }

    Write-UtkLog -Level Section "Mode"
    $wifiOnly = $props["persist.horusd.wifi.only.mode"] -eq "1"
    if ($wifiOnly) {
        Write-UtkLog "Mode:       WiFi-only (wifi.only.mode=1)"
    } else {
        Write-UtkLog "Mode:       dongle / receiver (wifi.only.mode=$($props['persist.horusd.wifi.only.mode']))"
    }
    $ssid = $props["persist.horusd.wifi.only.ssid"]
    $hasPassword = [bool]($props["persist.horusd.wifi.only.pw"] -or $props["persist.horusd.wifi.only.passwd"])
    if ($ssid) {
        Write-UtkLog "SSID:       $ssid  (password $(if ($hasPassword) { 'saved' } else { 'none: open network' }))"
    } else {
        Write-UtkLog "SSID:       (none saved)"
    }
    $serverIp = $props["persist.horusd.wifi.only.ip"]
    if ($serverIp) {
        $serverText = "${serverIp}:$($props['persist.horusd.wifi.only.port']) $($props['persist.horusd.wifi.only.proto'])"
        $local = Get-UtkLocalIPv4 | Where-Object { $_.IPAddress -eq $serverIp } | Select-Object -First 1
        if ($local) {
            Write-UtkLog "Server:     $serverText  (this PC, $($local.InterfaceAlias))"
        } else {
            Write-UtkLog "Server:     $serverText"
            if ($wifiOnly) {
                Write-UtkLog -Level Warn "The tracker connects to $serverIp, which is not an address of this PC."
            }
        }
    }
    Write-UtkLog -Level Detail "Standby: tstatic.stby=$($props['persist.lambda.tstatic.stby']) lost.stby=$($props['persist.lambda.lost.stby'])"

    Write-UtkLog -Level Section "State"
    Write-UtkLog "Services:   horusd $($props['init.svc.horusd']), wifid $($props['init.svc.wifid'])"
    $powerLine = & $lastEvent 'HORUS_CMD_POWER: \S+ -> \S+'
    $power = $null
    if ($powerLine -match 'HORUS_CMD_POWER: (\S+) -> (\S+)') {
        $power = $matches[2]
        Write-UtkLog "Power:      $power  (since $(& $eventTime $powerLine), was $($matches[1]))"
    } else {
        Write-UtkLog "Power:      unknown (no power change in the tracker log)"
    }
    $ip = @($sections["ip"]) | Select-Object -First 1
    if ($ip -match 'inet (\S+)') {
        Write-UtkLog "WiFi:       connected, tracker IP $($matches[1])"
    } else {
        $wifiLine = & $lastEvent 'CTRL-EVENT-(CONNECTED|DISCONNECTED)'
        $since = if ($wifiLine) { "  (last change $(& $eventTime $wifiLine))" } else { "" }
        Write-UtkLog "WiFi:       not connected$since"
    }
    if ($props["horusd.tracking.host.ip"]) {
        Write-UtkLog -Level Detail "horusd.tracking.host.ip = $($props['horusd.tracking.host.ip'])"
    }

    # Hints for the usual reasons a tracker does not show up in Devices.
    if ($props["init.svc.horusd"] -ne "running") {
        Write-UtkLog -Level Warn "horusd is not running: restart the tracker (hold the power button) or rerun ApplyWifi / RestoreDongle."
    }
    if ($wifiOnly -and $power -eq "STANDBY") {
        Write-UtkLog -Level Warn "The tracker is in standby: press its power button to wake it (start the service first)."
    }
    $sockFail = & $lastEvent 'connectsock fail'
    $sockOk = & $lastEvent 'pose_sock_onoff: connected|tcp_sock.*connected ok'
    if ($sockFail -and (-not $sockOk -or $events.IndexOf($sockFail) -gt $events.IndexOf($sockOk))) {
        Write-UtkLog -Level Warn "The tracker could not reach the server ${serverIp}:$($props['persist.horusd.wifi.only.port']) ($(& $eventTime $sockFail)): is the service running, and does the firewall allow that port?"
    }
    $authFail = & $lastEvent 'WRONG_KEY|SSID-TEMP-DISABLED|ASSOC-REJECT'
    $connected = & $lastEvent 'CTRL-EVENT-CONNECTED'
    if ($authFail -and (-not $connected -or $events.IndexOf($authFail) -gt $events.IndexOf($connected))) {
        Write-UtkLog -Level Warn "The tracker failed to join '$ssid' ($(& $eventTime $authFail)): check the SSID and password, or the router's band (2.4 / 5 GHz)."
    }

    Write-UtkLog -Level Section "Recent connection events (tracker log)"
    if ($events.Count -eq 0) {
        Write-UtkLog "(none in the tracker log)"
    } else {
        Write-UtkLog (($events | Select-Object -Last 15) -join "`n")
    }
}

function Get-UtkSavedWifiPassword {
    # The WiFi password already on the tracker, for writing the same SSID again without it.
    param(
        [Parameter(Mandatory = $true)][string]$AdbSerial,
        [Parameter(Mandatory = $true)][string]$Ssid
    )
    $saved = Get-UtkTrackerProps -AdbSerial $AdbSerial -Quiet -Step "reading the saved WiFi settings" -Names @(
        "persist.horusd.wifi.only.ssid", "persist.horusd.wifi.only.pw", "persist.horusd.wifi.only.passwd")
    $savedSsid = [string]$saved["persist.horusd.wifi.only.ssid"]
    $password = [string]$saved["persist.horusd.wifi.only.pw"]
    if (-not $password) {
        $password = [string]$saved["persist.horusd.wifi.only.passwd"]
    }
    if (-not $savedSsid) {
        throw "No WiFi password given, and the tracker has no saved WiFi settings to keep. Pass -Password (or -Password `"`" for an open network)."
    }
    if ($savedSsid -cne $Ssid) {
        throw "No WiFi password given, and the password saved on the tracker is for '$savedSsid', not '$Ssid'. Pass -Password for '$Ssid'."
    }
    if ($password) {
        $script:Redactions.Add($password)
        Write-UtkLog "WiFi password: kept the one saved on the tracker for '$Ssid'."
    } else {
        Write-UtkLog -Level Warn "WiFi password: the tracker has none saved for '$Ssid' (open network); keeping it empty."
    }
    return $password
}

function Set-UtkTrackerWifiOnly {
    <#
    .SYNOPSIS
    Writes the WiFi-only settings into the tracker connected over ADB.
    The tracker joins the SSID and connects back to ServerIp:PosePort. Frequency 0 lets it
    scan for the SSID, which is safer when the router channel is set to Auto.
    #>
    param(
        [string]$AdbSerial = "",
        [string]$Ssid = "",
        # Not passed: keep the password saved on the tracker (only for the same SSID).
        # "": no password (open network).
        [string]$Password = "",
        # This PC's address on the tracker's network, or "Auto" (see Resolve-UtkServerIp).
        [string]$ServerIp = "Auto",
        [int]$PosePort = 0,
        [string]$CountryCode = "CN",
        [string]$Frequency = "0",
        [string]$Proto = "udp",
        # persist.horusd.wifi.only.mode: 1 = WiFi-only.
        [string]$Mode = "1",
        # Also write persist.wifi.only.proto and timeout.recover (always done for udp).
        [switch]$OfficialUdpProps
    )
    $keepPassword = -not $PSBoundParameters.ContainsKey("Password")
    if ($Password) {
        $script:Redactions.Add($Password)
    }
    if (-not $Ssid) {
        throw "No SSID given. Pass -Ssid with the WiFi network the tracker should join."
    }

    Write-UtkLog -Level Section "Configuring device WiFi-only"
    $server = Resolve-UtkServerIp -ServerIp $ServerIp -Ssid $Ssid
    $effectivePosePort = Resolve-UtkPosePort -PosePort $PosePort
    $effectiveAdbSerial = Resolve-UtkAdbSerial -AdbSerial $AdbSerial
    Write-UtkLog "Server IP: $($server.Ip) - $($server.Reason)"
    if ($server.Warning) {
        Write-UtkLog -Level Warn $server.Warning
    }
    Write-UtkLog "Pose TCP port: $effectivePosePort"
    Write-UtkLog "ADB serial: $effectiveAdbSerial"
    Write-UtkLog -Level Detail "ADB: $(Resolve-UtkAdb)"

    if ($keepPassword) {
        $Password = Get-UtkSavedWifiPassword -AdbSerial $effectiveAdbSerial -Ssid $Ssid
    } elseif (-not $Password) {
        Write-UtkLog -Level Warn "Empty WiFi password: the tracker can only join an open network."
    }

    $props = [ordered]@{
        "persist.horusd.wifi.only.cc"    = $CountryCode
        "persist.horusd.wifi.only.freq"  = $Frequency
        "persist.horusd.wifi.only.ssid"  = $Ssid
        "persist.horusd.wifi.only.pw"    = $Password
        "persist.horusd.wifi.only.passwd" = $Password
        "persist.horusd.wifi.only.ip"    = $server.Ip
        "persist.horusd.wifi.only.port"  = [string]$effectivePosePort
        "persist.horusd.wifi.only.proto" = $Proto
        "persist.horusd.wifi.only.mode"  = $Mode
        # Official WiFi-only auto-sleep: pAS_TS enables table-static standby,
        # ROM also ships persist.lambda.lost.stby=1 (lost-tracking standby).
        "persist.lambda.tstatic.stby"    = "0"
        "persist.lambda.lost.stby"       = "0"
    }
    if ($OfficialUdpProps -or $Proto -eq "udp") {
        $props["persist.wifi.only.proto"] = $Proto
        $props["persist.horusd.timeout.recover"] = "0"
    }

    Write-UtkLog -Level Section "Writing WiFi-only properties"
    Set-UtkTrackerProps -AdbSerial $effectiveAdbSerial -Props $props

    Write-UtkLog -Level Section "Current properties"
    Assert-UtkTrackerProps -AdbSerial $effectiveAdbSerial -Expected $props

    Write-UtkLog -Level Section "Restarting horusd/wifid if init services exist"
    Invoke-UtkAdbShell -AdbSerial $effectiveAdbSerial -Step "restarting the tracker services" `
        -Command "setprop ctl.restart wifid; setprop ctl.restart horusd; sleep 2; getprop init.svc.wifid; getprop init.svc.horusd"

    Write-UtkLog -Level Section "Recent horusd/wifi logs"
    Invoke-UtkAdbShell -AdbSerial $effectiveAdbSerial -Step "reading the tracker log" `
        -Command "logcat -d -t 300 | grep -iE 'horusd|wifi_only|pose_sock|device_id|CONNECTED|CONNECTING|UNKNOWN ACTION|tracker|wifid' | tail -n 120"
}

function Restore-UtkTrackerDongleMode {
    <#
    .SYNOPSIS
    Clears the WiFi-only settings on the tracker connected over ADB (official receiver mode)
    without wiping userdata.
    #>
    param(
        [string]$AdbSerial = "",
        # Leave SSID, password, IP and port on the tracker (switching back needs no password).
        [switch]$KeepWifiOnlyEndpoint,
        [switch]$RestartDevice
    )
    $receiverModeProps = [ordered]@{
        "persist.horusd.wifi.only.mode" = "0"
        "persist.horusd.wifi.only.freq" = "0"
        "persist.horusd.timeout.recover" = "0"
        "persist.wifi.only.proto" = "udp"
        "persist.tracking.mode.wifipose" = "0"
        "persist.lambda.tstatic.stby" = "0"
        "persist.lambda.lost.stby" = "1"
    }
    $endpointProps = [ordered]@{}
    foreach ($name in @(
            "persist.vbp.host_name",
            "persist.horusd.wifi.only.ssid",
            "persist.horusd.wifi.only.pw",
            "persist.horusd.wifi.only.passwd",
            "persist.horusd.wifi.only.ip",
            "persist.horusd.wifi.only.port",
            "persist.horusd.wifi.only.proto")) {
        $endpointProps[$name] = ""
    }

    Write-UtkLog -Level Section "Restoring official dongle mode"
    $effectiveAdbSerial = Resolve-UtkAdbSerial -AdbSerial $AdbSerial
    Write-UtkLog "ADB serial: $effectiveAdbSerial"
    Write-UtkLog -Level Detail "ADB: $(Resolve-UtkAdb)"
    if ($KeepWifiOnlyEndpoint) {
        Write-UtkLog "This disables WiFi-only mode and keeps the WiFi-only endpoint props (SSID, password, IP, port)."
    } else {
        Write-UtkLog "This disables WiFi-only mode and clears the WiFi-only endpoint props without wiping userdata."
    }

    Write-UtkLog -Level Section "Before"
    [void](Get-UtkTrackerProps -AdbSerial $effectiveAdbSerial -Names $script:WifiOnlyProps)

    Write-UtkLog -Level Section "Stopping tracking services"
    Invoke-UtkAdbShell -AdbSerial $effectiveAdbSerial -Step "stopping the tracker services" `
        -Command "setprop ctl.stop horusd; setprop ctl.stop wifid; sleep 1; echo wifid=`$(getprop init.svc.wifid); echo horusd=`$(getprop init.svc.horusd)"

    Write-UtkLog -Level Section "Writing receiver-mode properties"
    Set-UtkTrackerProps -AdbSerial $effectiveAdbSerial -Props $receiverModeProps
    $expected = [ordered]@{}
    foreach ($entry in $receiverModeProps.GetEnumerator()) { $expected[$entry.Key] = $entry.Value }

    if (-not $KeepWifiOnlyEndpoint) {
        Write-UtkLog -Level Section "Clearing WiFi-only endpoint properties"
        Set-UtkTrackerProps -AdbSerial $effectiveAdbSerial -Props $endpointProps
        foreach ($entry in $endpointProps.GetEnumerator()) { $expected[$entry.Key] = $entry.Value }
    } else {
        Write-UtkLog -Level Section "Keeping WiFi-only endpoint properties"
    }
    # Checked before the services start (or the device reboots), only into the log file.
    Assert-UtkTrackerProps -AdbSerial $effectiveAdbSerial -Expected $expected -Quiet

    if ($RestartDevice) {
        Write-UtkLog -Level Section "Rebooting device"
        Invoke-UtkAdbShell -AdbSerial $effectiveAdbSerial -Step "rebooting the tracker" -Command "sync; reboot"
        Write-UtkLog "Device reboot requested. Run this again without -RestartDevice after it comes back if you want a final property/log snapshot."
        return
    }

    Write-UtkLog -Level Section "Starting tracking services"
    Invoke-UtkAdbShell -AdbSerial $effectiveAdbSerial -Step "starting the tracker services" `
        -Command "setprop ctl.start wifid; sleep 1; setprop ctl.start horusd; sleep 4; echo wifid=`$(getprop init.svc.wifid); echo horusd=`$(getprop init.svc.horusd)"

    Write-UtkLog -Level Section "After"
    [void](Get-UtkTrackerProps -AdbSerial $effectiveAdbSerial -Names $script:WifiOnlyProps)

    Write-UtkLog -Level Section "Recent receiver/wifi logs"
    Invoke-UtkAdbShell -AdbSerial $effectiveAdbSerial -Step "reading the tracker log" `
        -Command "logcat -d -t 200 | grep -iE 'horusd|wifid|wifi_only|receiver|dongle|tracker|pose_sock' | tail -n 80"
}
