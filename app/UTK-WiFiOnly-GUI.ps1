Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$ErrorActionPreference = "Stop"
$appScript = Join-Path $PSScriptRoot "UTK-WiFiOnly-App.ps1"

function Convert-PrefixLengthToMask {
    param([Parameter(Mandatory = $true)][int]$PrefixLength)

    $mask = [uint32]0
    for ($i = 0; $i -lt $PrefixLength; $i++) {
        $mask = $mask -bor ([uint32]1 -shl (31 - $i))
    }
    $bytes = [BitConverter]::GetBytes($mask)
    [Array]::Reverse($bytes)
    return ([System.Net.IPAddress]::new($bytes)).ToString()
}

function Get-PreferredIPv4Info {
    $route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue |
        Where-Object { $_.NextHop -and $_.NextHop -ne "0.0.0.0" } |
        Sort-Object RouteMetric, InterfaceMetric |
        Select-Object -First 1
    if (-not $route) {
        throw "No active IPv4 default route was found."
    }

    $ip = Get-NetIPAddress -AddressFamily IPv4 -InterfaceIndex $route.InterfaceIndex -ErrorAction Stop |
        Where-Object { $_.IPAddress -and $_.IPAddress -notlike "169.254.*" -and $_.IPAddress -ne "127.0.0.1" } |
        Select-Object -First 1
    if (-not $ip) {
        throw "No usable IPv4 address was found on the default-route adapter."
    }

    $adapter = Get-NetAdapter -InterfaceIndex $route.InterfaceIndex -ErrorAction Stop
    $dns = @(Get-DnsClientServerAddress -AddressFamily IPv4 -InterfaceIndex $route.InterfaceIndex -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty ServerAddresses)
    if (-not $dns -or $dns.Count -eq 0) {
        $dns = @($route.NextHop)
    }

    return [pscustomobject]@{
        InterfaceIndex = [int]$route.InterfaceIndex
        InterfaceAlias = $adapter.Name
        IPAddress = $ip.IPAddress
        PrefixLength = [int]$ip.PrefixLength
        SubnetMask = Convert-PrefixLengthToMask -PrefixLength ([int]$ip.PrefixLength)
        Gateway = $route.NextHop
        DnsServers = @($dns | Where-Object { $_ } | Select-Object -Unique)
    }
}

function Start-StaticIpAdmin {
    param([Parameter(Mandatory = $true)]$Info)

    $dnsLiteral = "@(" + (($Info.DnsServers | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ",") + ")"
    $adminScript = @"
`$ErrorActionPreference = "Stop"
`$alias = '$($Info.InterfaceAlias -replace "'", "''")'
`$ip = '$($Info.IPAddress)'
`$mask = '$($Info.SubnetMask)'
`$gateway = '$($Info.Gateway)'
`$dns = $dnsLiteral
netsh interface ip set address name="`$alias" static `$ip `$mask `$gateway 1
if (`$dns.Count -gt 0) {
    `$primaryDns = `$dns[0]
    netsh interface ip set dns name="`$alias" static `$primaryDns primary
    for (`$i = 1; `$i -lt `$dns.Count; `$i++) {
        `$dnsServer = `$dns[`$i]
        `$dnsIndex = `$i + 1
        netsh interface ip add dns name="`$alias" `$dnsServer index=`$dnsIndex
    }
}
Write-Host "Static IP applied to `${alias}: `$ip / `$mask gateway `$gateway"
Start-Sleep -Seconds 2
"@

    $tempScript = Join-Path $env:TEMP ("utk_static_ip_init_{0}.ps1" -f ([Guid]::NewGuid().ToString("N")))
    Set-Content -LiteralPath $tempScript -Value $adminScript -Encoding ASCII
    Start-Process -FilePath "powershell.exe" -Verb RunAs -WindowStyle Hidden -ArgumentList @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", $tempScript
    ) | Out-Null
}

$guiRootDir = Split-Path -Parent $PSScriptRoot
$guiSettingsPath = Join-Path $guiRootDir "configs\gui_settings.json"

function Read-GuiSettings {
    $settings = [ordered]@{
        battery_alert_enabled = $true
        battery_alert_threshold = 5
        battery_alert_desktop = $true
        battery_alert_xsoverlay = $false
    }
    if (Test-Path -LiteralPath $guiSettingsPath) {
        try {
            $saved = Get-Content -LiteralPath $guiSettingsPath -Raw | ConvertFrom-Json
            foreach ($key in @($settings.Keys)) {
                if ($saved.PSObject.Properties[$key]) {
                    $settings[$key] = $saved.$key
                }
            }
        } catch {
            # A broken settings file falls back to the defaults.
        }
    }
    return $settings
}

function Save-GuiSettings {
    $settings = [ordered]@{
        battery_alert_enabled = [bool]$batteryAlertCheck.Checked
        battery_alert_threshold = [int]$batteryThresholdBox.Value
        battery_alert_desktop = [bool]$batteryDesktopCheck.Checked
        battery_alert_xsoverlay = [bool]$batteryXsoCheck.Checked
    }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $guiSettingsPath) | Out-Null
    $settings | ConvertTo-Json | Set-Content -LiteralPath $guiSettingsPath -Encoding ASCII
}

function Get-TrackerBatteryLevels {
    $fromApi = Get-TrackerDevicesFromApi
    if ($null -ne $fromApi) {
        foreach ($device in $fromApi) {
            if ($null -ne $device.BatteryPercent) {
                [pscustomobject]@{
                    Name = if ($device.TrackerSN) { [string]$device.TrackerSN } else { [string]$device.IP }
                    Percent = [int]$device.BatteryPercent
                }
            }
        }
        return
    }
    # No service answering: no battery levels.
    return @()
}

function Send-XSOverlayNotification {
    param([string]$Title, [string]$Message)
    # XSOverlay notification API: one JSON datagram to UDP 42069 on this PC.
    $payload = [ordered]@{
        messageType = 1
        index = 0
        timeout = 6.0
        height = 120.0
        opacity = 1.0
        volume = 0.7
        audioPath = "default"
        title = $Title
        content = $Message
        useBase64Icon = $false
        icon = "warning"
        sourceApp = "UTK WiFi Tracker"
    } | ConvertTo-Json -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
    $udp = New-Object System.Net.Sockets.UdpClient
    try {
        [void]$udp.Send($bytes, $bytes.Length, "127.0.0.1", 42069)
    } finally {
        $udp.Close()
    }
}

function Send-BatteryAlert {
    param([string]$Title, [string]$Message)
    $sent = @()
    if ($batteryDesktopCheck.Checked) {
        $batteryNotifyIcon.Visible = $true
        $batteryNotifyIcon.ShowBalloonTip(10000, $Title, $Message, [System.Windows.Forms.ToolTipIcon]::Warning)
        $sent += "desktop"
    }
    if ($batteryXsoCheck.Checked) {
        try {
            Send-XSOverlayNotification -Title $Title -Message $Message
            $sent += "XSOverlay"
        } catch {
            $statusBox.Text = "XSOverlay notification failed: $($_.Exception.Message)"
        }
    }
    return $sent
}

# Trackers already announced while at or below the threshold; cleared when they recover.
$batteryAlerted = @{}

function Invoke-BatteryAlertCheck {
    if (-not $batteryAlertCheck.Checked) {
        return
    }
    $threshold = [int]$batteryThresholdBox.Value
    $newlyLow = @()
    foreach ($tracker in @(Get-TrackerBatteryLevels)) {
        if ($tracker.Percent -le 0) {
            continue
        }
        if ($tracker.Percent -le $threshold) {
            if (-not $batteryAlerted.ContainsKey($tracker.Name)) {
                $batteryAlerted[$tracker.Name] = $true
                $newlyLow += $tracker
            }
        } else {
            $batteryAlerted.Remove($tracker.Name)
        }
    }
    # One notification per tracker, so its name and level are in the title.
    foreach ($tracker in $newlyLow) {
        [void](Send-BatteryAlert -Title "$($tracker.Name)  Battery $($tracker.Percent)%" -Message "Low battery (alert at $threshold% or below)")
    }
    if ($newlyLow.Count -gt 0) {
        $statusBox.Text = "Low battery: " + (($newlyLow | ForEach-Object { "$($_.Name) $($_.Percent)%" }) -join ", ")
    }
}

function Start-AppProcess {
    param(
        [Parameter(Mandatory = $true)][string[]]$ExtraArgs,
        [switch]$Visible
    )

    $argsList = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", $appScript
    ) + $ExtraArgs
    if ($Visible) {
        # The window would close at once on a failure; keep it open (details: logs\app\).
        $argsList += "-PauseOnError"
    }

    $style = if ($Visible) { "Normal" } else { "Hidden" }
    $argumentText = (($argsList | ForEach-Object {
        $text = [string]$_
        if ($text -match '[\s"]') {
            '"' + ($text -replace '"', '\"') + '"'
        } else {
            $text
        }
    }) -join " ")
    Start-Process -FilePath "powershell.exe" -ArgumentList $argumentText -WindowStyle $style | Out-Null
}

function Get-TrackerDevices {
    $fromApi = Get-TrackerDevicesFromApi
    if ($null -ne $fromApi) {
        return $fromApi
    }
    # Fallback for a service started before the control API had "devices": slow, it spawns the app.
    $output =@(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $appScript -Action DevicesTsv 2>$null)
    if (-not $output -or $output.Count -lt 2) {
        return @()
    }
    $headers = @($output[0] -split "`t")
    $items = @()
    foreach ($line in @($output | Select-Object -Skip 1)) {
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }
        $parts = @($line -split "`t", $headers.Count)
        $item = [ordered]@{}
        for ($i = 0; $i -lt $headers.Count; $i++) {
            $value = if ($i -lt $parts.Count) { $parts[$i] } else { "" }
            $item[$headers[$i]] = $value
        }
        $items += [pscustomobject]$item
    }
    return $items
}

function Get-ServiceApiEndpoint {
    # The running service publishes its HTTP API address and key file in configs\server.runtime.json.
    $runtimeFile = Join-Path $guiRootDir "configs\server.runtime.json"
    if (-not (Test-Path -LiteralPath $runtimeFile)) {
        throw "Service API is not available. Start Service first."
    }
    $runtime = Get-Content -LiteralPath $runtimeFile -Raw | ConvertFrom-Json
    if (-not $runtime.http_api_url) {
        throw "The running service has its HTTP API turned off (http_api_port 0)."
    }
    $key = ""
    if ($runtime.http_api_key_file -and (Test-Path -LiteralPath $runtime.http_api_key_file)) {
        $key = (Get-Content -LiteralPath $runtime.http_api_key_file -Raw).Trim()
    } elseif ($runtime.config_file -and (Test-Path -LiteralPath $runtime.config_file)) {
        $key = [string]((Get-Content -LiteralPath $runtime.config_file -Raw | ConvertFrom-Json).http_api_key)
    }
    return [pscustomobject]@{ Url = [string]$runtime.http_api_url; Key = $key }
}

function Invoke-ServiceApi {
    # Calls the keepalive service's HTTP API and returns its JSON reply. Waits are bounded
    # so a stuck service cannot freeze the window.
    param(
        [ValidateSet("GET", "POST")][string]$Method = "GET",
        [Parameter(Mandatory = $true)][string]$Path
    )
    $endpoint = Get-ServiceApiEndpoint
    $request = [System.Net.HttpWebRequest]::Create("$($endpoint.Url)$Path")
    $request.Method = $Method
    $request.Proxy = $null
    $request.Timeout = 2000
    $request.ReadWriteTimeout = 2000
    $request.Headers["Authorization"] = "Bearer $($endpoint.Key)"
    if ($Method -eq "POST") {
        $request.ContentLength = 0
    }
    try {
        $response = $request.GetResponse()
    } catch [System.Net.WebException] {
        $response = $_.Exception.Response
        if (-not $response) {
            throw "Service API is not available. Start Service first (or restart it once to enable the API)."
        }
    }
    try {
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $reply = $reader.ReadToEnd() | ConvertFrom-Json
    } finally {
        $response.Close()
    }
    if (-not $reply.ok) {
        throw "$Method $Path failed: $($reply.error)"
    }
    return $reply
}

function Invoke-ControlApi {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("power-off", "identify")][string]$Command,
        [string]$Ip = "all"
    )

    $target = if ([string]::IsNullOrWhiteSpace($Ip)) { "all" } else { $Ip }
    $reply = Invoke-ServiceApi -Method POST -Path "/trackers/$([uri]::EscapeDataString($target))/$Command"
    return @($reply.sent)
}

function Get-TrackerDevicesFromApi {
    # $null when no service with the HTTP API is running.
    try {
        $reply = Invoke-ServiceApi -Path "/devices"
    } catch {
        return $null
    }
    # The comma keeps an empty list from collapsing to $null, which would mean "no API".
    return ,@($reply.devices)
}

function Invoke-TrackerPowerOff {
    param([string]$Ip = "all")
    try {
        return "Power off sent to: $((Invoke-ControlApi -Command "power-off" -Ip $Ip) -join ', ')"
    } catch {
        if ($Ip -ne "all" -or $_.Exception.Message -notmatch 'no_connected_target$') {
            throw
        }
        return "No trackers connected: nothing to power off."
    }
}

function Invoke-TrackerIdentify {
    param([Parameter(Mandatory = $true)][string]$Ip)
    return "Identify (LED blink) sent to: $((Invoke-ControlApi -Command "identify" -Ip $Ip) -join ', ')"
}

function Show-DevicesWindow {
    $devicesForm = New-Object System.Windows.Forms.Form
    $devicesForm.Text = "Connected UTK Devices"
    $devicesForm.StartPosition = "CenterParent"
    $devicesForm.Size = New-Object System.Drawing.Size(980, 500)
    $devicesForm.MinimumSize = New-Object System.Drawing.Size(860, 390)
    $devicesForm.Font = $font
    $devicesForm.BackColor = [System.Drawing.Color]::FromArgb(245, 247, 250)

    $headerLabel = New-Object System.Windows.Forms.Label
    $headerLabel.Text = "Connected trackers"
    $headerLabel.Font = New-Object System.Drawing.Font("Microsoft YaHei UI", 12, [System.Drawing.FontStyle]::Bold)
    $headerLabel.Location = New-Object System.Drawing.Point(14, 12)
    $headerLabel.Size = New-Object System.Drawing.Size(260, 26)
    $devicesForm.Controls.Add($headerLabel)

    $hintLabel = New-Object System.Windows.Forms.Label
    $hintLabel.Text = "Select one tracker for single-device actions."
    $hintLabel.ForeColor = [System.Drawing.Color]::FromArgb(94, 103, 115)
    $hintLabel.Location = New-Object System.Drawing.Point(280, 16)
    $hintLabel.Size = New-Object System.Drawing.Size(390, 22)
    $devicesForm.Controls.Add($hintLabel)

    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Location = New-Object System.Drawing.Point(14, 46)
    $grid.Size = New-Object System.Drawing.Size(710, 350)
    $grid.Anchor = "Top,Bottom,Left,Right"
    $grid.ReadOnly = $true
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.RowHeadersVisible = $false
    $grid.SelectionMode = "FullRowSelect"
    $grid.AutoSizeColumnsMode = "Fill"
    $grid.BackgroundColor = [System.Drawing.Color]::White
    $grid.BorderStyle = "FixedSingle"
    $grid.EnableHeadersVisualStyles = $false
    $grid.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 237, 244)
    $grid.ColumnHeadersDefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(35, 42, 52)
    foreach ($column in @("IP", "PeerPort", "TcpPort", "State", "TrackerSN", "Battery", "DeviceSN", "Firmware", "LastPoseAgeMs", "PoseStatus")) {
        [void]$grid.Columns.Add($column, $column)
    }
    $devicesForm.Controls.Add($grid)

    $sidePanel = New-Object System.Windows.Forms.Panel
    $sidePanel.Location = New-Object System.Drawing.Point(742, 46)
    $sidePanel.Size = New-Object System.Drawing.Size(210, 350)
    $sidePanel.Anchor = "Top,Bottom,Right"
    $sidePanel.BackColor = [System.Drawing.Color]::White
    $sidePanel.BorderStyle = "FixedSingle"
    $devicesForm.Controls.Add($sidePanel)

    $actionsLabel = New-Object System.Windows.Forms.Label
    $actionsLabel.Text = "Device actions"
    $actionsLabel.Font = New-Object System.Drawing.Font("Microsoft YaHei UI", 10, [System.Drawing.FontStyle]::Bold)
    $actionsLabel.Location = New-Object System.Drawing.Point(14, 14)
    $actionsLabel.Size = New-Object System.Drawing.Size(170, 24)
    $sidePanel.Controls.Add($actionsLabel)

    $selectedLabel = New-Object System.Windows.Forms.Label
    $selectedLabel.Text = "Selected: none"
    $selectedLabel.Location = New-Object System.Drawing.Point(14, 50)
    $selectedLabel.Size = New-Object System.Drawing.Size(180, 42)
    $selectedLabel.ForeColor = [System.Drawing.Color]::FromArgb(72, 81, 94)
    $sidePanel.Controls.Add($selectedLabel)

    $powerOneButton = New-Object System.Windows.Forms.Button
    $powerOneButton.Text = "Power Off Selected"
    $powerOneButton.Location = New-Object System.Drawing.Point(14, 106)
    $powerOneButton.Size = New-Object System.Drawing.Size(180, 34)
    $sidePanel.Controls.Add($powerOneButton)

    $identifyButton = New-Object System.Windows.Forms.Button
    $identifyButton.Text = "Identify Selected (LED)"
    $identifyButton.Location = New-Object System.Drawing.Point(14, 232)
    $identifyButton.Size = New-Object System.Drawing.Size(180, 34)
    $sidePanel.Controls.Add($identifyButton)

    $sideNote = New-Object System.Windows.Forms.Label
    $sideNote.Text = "This sends APF once through the running keepalive service."
    $sideNote.Location = New-Object System.Drawing.Point(14, 154)
    $sideNote.Size = New-Object System.Drawing.Size(180, 70)
    $sideNote.ForeColor = [System.Drawing.Color]::FromArgb(94, 103, 115)
    $sidePanel.Controls.Add($sideNote)

    $refreshButton = New-Object System.Windows.Forms.Button
    $refreshButton.Text = "Refresh"
    $refreshButton.Location = New-Object System.Drawing.Point(14, 412)
    $refreshButton.Size = New-Object System.Drawing.Size(95, 30)
    $refreshButton.Anchor = "Bottom,Left"
    $devicesForm.Controls.Add($refreshButton)

    $statusLabel = New-Object System.Windows.Forms.Label
    $statusLabel.Location = New-Object System.Drawing.Point(120, 418)
    $statusLabel.Size = New-Object System.Drawing.Size(520, 24)
    $statusLabel.Anchor = "Bottom,Left,Right"
    $statusLabel.ForeColor = [System.Drawing.Color]::FromArgb(72, 81, 94)
    $devicesForm.Controls.Add($statusLabel)

    $powerAllButton = New-Object System.Windows.Forms.Button
    $powerAllButton.Text = "Power Off All"
    $powerAllButton.Location = New-Object System.Drawing.Point(742, 412)
    $powerAllButton.Size = New-Object System.Drawing.Size(100, 30)
    $powerAllButton.Anchor = "Bottom,Right"
    $devicesForm.Controls.Add($powerAllButton)

    $closeDevicesButton = New-Object System.Windows.Forms.Button
    $closeDevicesButton.Text = "Close"
    $closeDevicesButton.Location = New-Object System.Drawing.Point(852, 412)
    $closeDevicesButton.Size = New-Object System.Drawing.Size(95, 30)
    $closeDevicesButton.Anchor = "Bottom,Right"
    $devicesForm.Controls.Add($closeDevicesButton)

    function Get-SelectedTrackerIp {
        if ($grid.SelectedRows.Count -le 0) {
            return ""
        }
        return [string]$grid.SelectedRows[0].Cells["IP"].Value
    }

    function Update-SelectedLabel {
        $ip = Get-SelectedTrackerIp
        if ($ip) {
            $selectedLabel.Text = "Selected:`r`n$ip"
        } else {
            $selectedLabel.Text = "Selected: none"
        }
    }

    function Refresh-DeviceGrid {
        try {
            $rows = @(Get-TrackerDevices)
            $grid.Rows.Clear()
            foreach ($row in $rows) {
                $rowIndex = $grid.Rows.Add()
                $values = @(
                    [string]$row.IP,
                    [string]$row.PeerPort,
                    [string]$row.TcpPort,
                    [string]$row.State,
                    [string]$row.TrackerSN,
                    [string]$row.Battery,
                    [string]$row.DeviceSN,
                    [string]$row.Firmware,
                    [string]$row.LastPoseAgeMs,
                    [string]$row.PoseStatus
                )
                for ($i = 0; $i -lt $values.Count; $i++) {
                    $grid.Rows[$rowIndex].Cells[$i].Value = $values[$i]
                }
            }
            if ($grid.Rows.Count -gt 0) {
                $grid.Rows[0].Selected = $true
            }
            Update-SelectedLabel
            $statusLabel.Text = "Found $($rows.Count) tracker device(s). Last refresh: $(Get-Date -Format 'HH:mm:ss')"
        } catch {
            $statusLabel.Text = "Refresh failed: $($_.Exception.Message)"
        }
    }

    $refreshButton.Add_Click({ Refresh-DeviceGrid })
    $grid.Add_SelectionChanged({ Update-SelectedLabel })
    $powerOneButton.Add_Click({
        $ip = Get-SelectedTrackerIp
        if (-not $ip) {
            [System.Windows.Forms.MessageBox]::Show("Select a tracker first.", "No tracker selected", "OK", "Information") | Out-Null
            return
        }
        $answer = [System.Windows.Forms.MessageBox]::Show("Power off tracker $ip?", "Confirm power off", "YesNo", "Warning")
        if ($answer -ne "Yes") {
            return
        }
        try {
            $statusLabel.Text = Invoke-TrackerPowerOff -Ip $ip
            Start-Sleep -Milliseconds 200
            Refresh-DeviceGrid
        } catch {
            $statusLabel.Text = $_.Exception.Message
        }
    })
    $identifyButton.Add_Click({
        $ip = Get-SelectedTrackerIp
        if (-not $ip) {
            [System.Windows.Forms.MessageBox]::Show("Select a tracker first.", "No tracker selected", "OK", "Information") | Out-Null
            return
        }
        try {
            $statusLabel.Text = Invoke-TrackerIdentify -Ip $ip
        } catch {
            $statusLabel.Text = $_.Exception.Message
        }
    })
    $powerAllButton.Add_Click({
        $answer = [System.Windows.Forms.MessageBox]::Show("Power off all connected trackers?", "Confirm power off all", "YesNo", "Warning")
        if ($answer -ne "Yes") {
            return
        }
        try {
            $statusLabel.Text = Invoke-TrackerPowerOff -Ip "all"
            Start-Sleep -Milliseconds 200
            Refresh-DeviceGrid
        } catch {
            $statusLabel.Text = $_.Exception.Message
        }
    })
    $closeDevicesButton.Add_Click({ $devicesForm.Close() })
    Refresh-DeviceGrid
    [void]$devicesForm.ShowDialog($form)
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "UTK WiFi-only One Click"
$form.StartPosition = "CenterScreen"
$form.Size = New-Object System.Drawing.Size(700, 500)
$form.FormBorderStyle = "FixedDialog"
$form.MaximizeBox = $false

$font = New-Object System.Drawing.Font("Microsoft YaHei UI", 9)
$form.Font = $font

$title = New-Object System.Windows.Forms.Label
$title.Text = "VIVE Ultimate Tracker WiFi-only"
$title.Font = New-Object System.Drawing.Font("Microsoft YaHei UI", 13, [System.Drawing.FontStyle]::Bold)
$title.Location = New-Object System.Drawing.Point(22, 18)
$title.Size = New-Object System.Drawing.Size(390, 28)
$form.Controls.Add($title)

$devicesButton = New-Object System.Windows.Forms.Button
$devicesButton.Text = "Devices"
$devicesButton.Location = New-Object System.Drawing.Point(580, 18)
$devicesButton.Size = New-Object System.Drawing.Size(84, 28)
$form.Controls.Add($devicesButton)

$ssidLabel = New-Object System.Windows.Forms.Label
$ssidLabel.Text = "WiFi SSID"
$ssidLabel.Location = New-Object System.Drawing.Point(24, 68)
$ssidLabel.Size = New-Object System.Drawing.Size(130, 24)
$form.Controls.Add($ssidLabel)

$ssidBox = New-Object System.Windows.Forms.TextBox
$ssidBox.Text = ""
$ssidBox.Location = New-Object System.Drawing.Point(160, 66)
$ssidBox.Size = New-Object System.Drawing.Size(300, 24)
$form.Controls.Add($ssidBox)

$passwordLabel = New-Object System.Windows.Forms.Label
$passwordLabel.Text = "WiFi Password"
$passwordLabel.Location = New-Object System.Drawing.Point(24, 106)
$passwordLabel.Size = New-Object System.Drawing.Size(130, 24)
$form.Controls.Add($passwordLabel)

$passwordBox = New-Object System.Windows.Forms.TextBox
$passwordBox.Text = ""
$passwordBox.UseSystemPasswordChar = $true
$passwordBox.Location = New-Object System.Drawing.Point(160, 104)
$passwordBox.Size = New-Object System.Drawing.Size(300, 24)
$form.Controls.Add($passwordBox)

$serverIpLabel = New-Object System.Windows.Forms.Label
$serverIpLabel.Text = "Local PC IP"
$serverIpLabel.Location = New-Object System.Drawing.Point(24, 144)
$serverIpLabel.Size = New-Object System.Drawing.Size(130, 24)
$form.Controls.Add($serverIpLabel)

$serverIpBox = New-Object System.Windows.Forms.TextBox
$serverIpBox.Text = ""
$serverIpBox.Location = New-Object System.Drawing.Point(160, 142)
$serverIpBox.Size = New-Object System.Drawing.Size(180, 24)
$form.Controls.Add($serverIpBox)

$initButton = New-Object System.Windows.Forms.Button
$initButton.Text = "Initialize"
$initButton.Location = New-Object System.Drawing.Point(350, 140)
$initButton.Size = New-Object System.Drawing.Size(110, 28)
$form.Controls.Add($initButton)

$firewallCheck = New-Object System.Windows.Forms.CheckBox
$firewallCheck.Text = "Add firewall rule (UAC)"
$firewallCheck.Checked = $false
$firewallCheck.Location = New-Object System.Drawing.Point(160, 214)
$firewallCheck.Size = New-Object System.Drawing.Size(210, 24)
$form.Controls.Add($firewallCheck)

$debugModeCheck = New-Object System.Windows.Forms.CheckBox
$debugModeCheck.Text = "Debug mode"
$debugModeCheck.Checked = $false
$debugModeCheck.Location = New-Object System.Drawing.Point(370, 214)
$debugModeCheck.Size = New-Object System.Drawing.Size(120, 24)
$form.Controls.Add($debugModeCheck)

$guiSettings = Read-GuiSettings

$batteryAlertCheck = New-Object System.Windows.Forms.CheckBox
$batteryAlertCheck.Text = "Low battery alert at or below"
$batteryAlertCheck.Checked = [bool]$guiSettings.battery_alert_enabled
$batteryAlertCheck.Location = New-Object System.Drawing.Point(24, 380)
$batteryAlertCheck.Size = New-Object System.Drawing.Size(200, 24)
$form.Controls.Add($batteryAlertCheck)

$batteryThresholdBox = New-Object System.Windows.Forms.NumericUpDown
$batteryThresholdBox.Minimum = 1
$batteryThresholdBox.Maximum = 100
$batteryThresholdBox.Value = [Math]::Min(100, [Math]::Max(1, [int]$guiSettings.battery_alert_threshold))
$batteryThresholdBox.Location = New-Object System.Drawing.Point(226, 380)
$batteryThresholdBox.Size = New-Object System.Drawing.Size(52, 24)
$form.Controls.Add($batteryThresholdBox)

$batteryPercentLabel = New-Object System.Windows.Forms.Label
$batteryPercentLabel.Text = "%"
$batteryPercentLabel.Location = New-Object System.Drawing.Point(280, 383)
$batteryPercentLabel.Size = New-Object System.Drawing.Size(20, 20)
$form.Controls.Add($batteryPercentLabel)

$batteryDesktopCheck = New-Object System.Windows.Forms.CheckBox
$batteryDesktopCheck.Text = "Desktop"
$batteryDesktopCheck.Checked = [bool]$guiSettings.battery_alert_desktop
$batteryDesktopCheck.Location = New-Object System.Drawing.Point(310, 380)
$batteryDesktopCheck.Size = New-Object System.Drawing.Size(80, 24)
$form.Controls.Add($batteryDesktopCheck)

$batteryXsoCheck = New-Object System.Windows.Forms.CheckBox
$batteryXsoCheck.Text = "XSOverlay"
$batteryXsoCheck.Checked = [bool]$guiSettings.battery_alert_xsoverlay
$batteryXsoCheck.Location = New-Object System.Drawing.Point(392, 380)
$batteryXsoCheck.Size = New-Object System.Drawing.Size(96, 24)
$form.Controls.Add($batteryXsoCheck)

$batteryTestButton = New-Object System.Windows.Forms.Button
$batteryTestButton.Text = "Test"
$batteryTestButton.Location = New-Object System.Drawing.Point(490, 378)
$batteryTestButton.Size = New-Object System.Drawing.Size(70, 26)
$form.Controls.Add($batteryTestButton)


$batteryNotifyIcon = New-Object System.Windows.Forms.NotifyIcon
$batteryNotifyIcon.Icon = [System.Drawing.SystemIcons]::Warning
$batteryNotifyIcon.Text = "UTK WiFi tracker"

$statusBox = New-Object System.Windows.Forms.TextBox
$statusBox.Multiline = $true
$statusBox.ReadOnly = $true
$statusBox.ScrollBars = "Vertical"
$statusBox.Location = New-Object System.Drawing.Point(24, 250)
$statusBox.Size = New-Object System.Drawing.Size(632, 122)
$statusBox.Text = "Normal mode starts compact UDP with ACK-on-connect and paced 50 Hz binary UTKP. Periodic ATM21 refresh is disabled because it can trigger lost-tracking flashes."
$form.Controls.Add($statusBox)

$serviceButton = New-Object System.Windows.Forms.Button
$serviceButton.Text = "Start Service"
$serviceButton.Location = New-Object System.Drawing.Point(24, 412)
$serviceButton.Size = New-Object System.Drawing.Size(112, 30)
$form.Controls.Add($serviceButton)

$flashButton = New-Object System.Windows.Forms.Button
$flashButton.Text = "Flash WiFi"
$flashButton.Location = New-Object System.Drawing.Point(146, 412)
$flashButton.Size = New-Object System.Drawing.Size(100, 30)
$form.Controls.Add($flashButton)

$dongleButton = New-Object System.Windows.Forms.Button
$dongleButton.Text = "Dongle Mode"
$dongleButton.Location = New-Object System.Drawing.Point(256, 412)
$dongleButton.Size = New-Object System.Drawing.Size(112, 30)
$form.Controls.Add($dongleButton)

$statusButton = New-Object System.Windows.Forms.Button
$statusButton.Text = "Status"
$statusButton.Location = New-Object System.Drawing.Point(378, 412)
$statusButton.Size = New-Object System.Drawing.Size(100, 30)
$form.Controls.Add($statusButton)

$stopButton = New-Object System.Windows.Forms.Button
$stopButton.Text = "Stop"
$stopButton.Location = New-Object System.Drawing.Point(488, 412)
$stopButton.Size = New-Object System.Drawing.Size(90, 30)
$form.Controls.Add($stopButton)

$closeButton = New-Object System.Windows.Forms.Button
$closeButton.Text = "Close"
$closeButton.Location = New-Object System.Drawing.Point(588, 412)
$closeButton.Size = New-Object System.Drawing.Size(90, 30)
$form.Controls.Add($closeButton)

# Detecting the IP queries the network stack (CIM) and takes a moment, so it runs in a
# background runspace after the window is up; a timer picks up the result on the UI thread.
$detectingIpText = "Detecting local PC IP..."
$statusBox.Text = $detectingIpText
$ipDetectPs = [PowerShell]::Create()
[void]$ipDetectPs.AddScript(@"
`$ErrorActionPreference = "Stop"
function Convert-PrefixLengthToMask {${function:Convert-PrefixLengthToMask}}
function Get-PreferredIPv4Info {${function:Get-PreferredIPv4Info}}
Get-PreferredIPv4Info
"@)
$ipDetectResult = $null
$ipDetectTimer = New-Object System.Windows.Forms.Timer
$ipDetectTimer.Interval = 100
$ipDetectTimer.Add_Tick({
    if (-not $ipDetectResult.IsCompleted) {
        return
    }
    $ipDetectTimer.Stop()
    $initialInfo = $null
    try {
        $initialInfo = @($ipDetectPs.EndInvoke($ipDetectResult)) | Select-Object -First 1
    } catch {
    }
    $ipDetectPs.Dispose()
    # Leave anything the user already typed or a newer status message alone.
    if ($initialInfo -and $initialInfo.IPAddress) {
        if ([string]::IsNullOrWhiteSpace($serverIpBox.Text)) {
            $serverIpBox.Text = $initialInfo.IPAddress
        }
        if ($statusBox.Text -eq $detectingIpText) {
            $statusBox.Text = "Detected local PC IP $($initialInfo.IPAddress) on $($initialInfo.InterfaceAlias). Click Initialize to lock it as static before flashing WiFi."
        }
    } elseif ($statusBox.Text -eq $detectingIpText) {
        $statusBox.Text = "Could not auto-detect local PC IP. Enter it manually or click Initialize after connecting the PC to the router."
    }
})
$form.Add_Shown({
    $script:ipDetectResult = $ipDetectPs.BeginInvoke()
    $ipDetectTimer.Start()
})

$initButton.Add_Click({
    try {
        $info = Get-PreferredIPv4Info
        $serverIpBox.Text = $info.IPAddress
        Start-StaticIpAdmin -Info $info
        $statusBox.Text = "Admin static-IP setup requested for $($info.InterfaceAlias): $($info.IPAddress). Approve UAC, then use Flash WiFi to burn this IP into the tracker."
    } catch {
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, "Initialize failed", "OK", "Error") | Out-Null
        $statusBox.Text = "Initialize failed: $($_.Exception.Message)"
    }
})

$serviceButton.Add_Click({
    # Service settings come from configs\server.json (server defaults for anything not in it).
    if ($firewallCheck.Checked) {
        # Needs Administrator: its own elevated window (UAC).
        Start-Process -FilePath "powershell.exe" -Verb RunAs -ArgumentList (@(
            "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$appScript`"", "-Action", "Firewall", "-PauseOnError"
        ) -join " ") | Out-Null
    }
    # start.cmd: build the driver if needed, start the service (it registers the driver), status.
    $argsList = @("-PauseOnError")
    if ($debugModeCheck.Checked) {
        $argsList += "-DebugLog"
    }
    $startCmd = Join-Path $PSScriptRoot "start.cmd"
    # The window closes by itself on success; -PauseOnError keeps it open on a failure.
    $env:UTK_NO_PAUSE = "1"
    try {
        Start-Process -FilePath "cmd.exe" -ArgumentList "/c `"`"$startCmd`" $($argsList -join ' ')`"" | Out-Null
    } finally {
        Remove-Item Env:UTK_NO_PAUSE -ErrorAction SilentlyContinue
    }
    if ($debugModeCheck.Checked) {
        $statusBox.Text = "Debug service start requested. This is heavier and intended for captures."
    } else {
        $statusBox.Text = "Service start requested. Keep this running first, then let the tracker connect to WiFi."
    }
})

$flashButton.Add_Click({
    if ([string]::IsNullOrWhiteSpace($ssidBox.Text)) {
        [System.Windows.Forms.MessageBox]::Show("Please enter the WiFi SSID. (Leave the password empty to keep the one saved on the tracker.)", "Missing info", "OK", "Warning") | Out-Null
        return
    }
    if ([string]::IsNullOrWhiteSpace($serverIpBox.Text)) {
        [System.Windows.Forms.MessageBox]::Show("Please initialize or enter Local PC IP before flashing WiFi.", "Missing IP", "OK", "Warning") | Out-Null
        return
    }

    $argsList = @(
        "-Action", "ApplyWifi",
        "-Ssid", $ssidBox.Text,
        "-ServerIp", $serverIpBox.Text,
        "-Proto", "udp",
        "-Frequency", "0"
    )
    # Empty: keep the password saved on the tracker (same SSID only).
    if ($passwordBox.Text) {
        $argsList += @("-Password", $passwordBox.Text)
    }

    Start-AppProcess -ExtraArgs $argsList -Visible
    $statusBox.Text = "WiFi-only flash requested with ServerIp=$($serverIpBox.Text), UDP props, and full-scan frequency. Use this only when needed."
})

$dongleButton.Add_Click({
    Start-AppProcess -ExtraArgs @("-Action", "RestoreDongle") -Visible
    $statusBox.Text = "Dongle mode restore requested. After it finishes, the tracker should be visible to VIVE Hub through the official receiver path."
})

$statusButton.Add_Click({
    Start-AppProcess -ExtraArgs @("-Action", "Status") -Visible
})

$devicesButton.Add_Click({
    Show-DevicesWindow
})

$stopButton.Add_Click({
    Start-AppProcess -ExtraArgs @("-Action", "StopService") -Visible
    $statusBox.Text = "Stop command sent."
})

$closeButton.Add_Click({
    $form.Close()
})

function Update-BatteryAlertControls {
    $enabled = $batteryAlertCheck.Checked
    $batteryThresholdBox.Enabled = $enabled
    $batteryDesktopCheck.Enabled = $enabled
    $batteryXsoCheck.Enabled = $enabled
}

$batteryAlertCheck.Add_CheckedChanged({
    Update-BatteryAlertControls
    Save-GuiSettings
    if ($batteryAlertCheck.Checked) {
        Invoke-BatteryAlertCheck
    }
})
$batteryThresholdBox.Add_ValueChanged({ Save-GuiSettings })
$batteryDesktopCheck.Add_CheckedChanged({ Save-GuiSettings })
$batteryXsoCheck.Add_CheckedChanged({ Save-GuiSettings })
$batteryTestButton.Add_Click({
    $sent = @(Send-BatteryAlert -Title "TEST-TRACKER  Battery $([int]$batteryThresholdBox.Value)%" -Message "Test: low battery alerts look like this.")
    if ($sent.Count -eq 0) {
        $statusBox.Text = "Select Desktop and/or XSOverlay to test the battery alert."
    } else {
        $statusBox.Text = "Battery alert test sent to " + ($sent -join " and ") + "."
    }
})
Update-BatteryAlertControls

$batteryTimer = New-Object System.Windows.Forms.Timer
$batteryTimer.Interval = 30000
$batteryTimer.Add_Tick({
    try {
        Invoke-BatteryAlertCheck
    } catch {
        $statusBox.Text = "Battery check failed: $($_.Exception.Message)"
    }
})
$batteryTimer.Start()

$form.Add_FormClosed({
    $batteryTimer.Stop()
    $batteryNotifyIcon.Dispose()
})

[void]$form.ShowDialog()
