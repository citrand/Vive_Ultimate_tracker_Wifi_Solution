function Get-UtkApiEndpoint {
    # Where the running service's HTTP API is and its key, from the service's runtime file.
    $runtimeFile = (Get-UtkOptions).RuntimeFile
    if (-not (Test-Path -LiteralPath $runtimeFile)) {
        throw "Service API not reachable (no $runtimeFile; is the keepalive service running?)"
    }
    $runtime = Get-Content -LiteralPath $runtimeFile -Raw | ConvertFrom-Json
    if (-not $runtime.http_api_url) {
        throw "The running service has its HTTP API turned off (http_api_port 0)."
    }
    $key = ""
    if ($runtime.http_api_key_file -and (Test-Path -LiteralPath $runtime.http_api_key_file)) {
        $key = (Get-Content -LiteralPath $runtime.http_api_key_file -Raw).Trim()
    } elseif ($runtime.config_file -and (Test-Path -LiteralPath $runtime.config_file)) {
        # The key is set in the config itself.
        $key = [string]((Get-Content -LiteralPath $runtime.config_file -Raw | ConvertFrom-Json).http_api_key)
    }
    return [pscustomobject]@{ Url = [string]$runtime.http_api_url; Key = $key }
}

function Invoke-UtkApi {
    # Calls the running service's HTTP API and returns its JSON reply as an object.
    # Throws "Service API not reachable" when no service answers, or the API's error code.
    param(
        [ValidateSet("GET", "POST")][string]$Method = "GET",
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$TimeoutMs = 3000
    )
    $endpoint = Get-UtkApiEndpoint
    $request = [System.Net.HttpWebRequest]::Create("$($endpoint.Url)$Path")
    $request.Method = $Method
    $request.Proxy = $null
    $request.Timeout = $TimeoutMs
    $request.ReadWriteTimeout = $TimeoutMs
    $request.Headers["Authorization"] = "Bearer $($endpoint.Key)"
    if ($Method -eq "POST") {
        $request.ContentLength = 0
    }
    try {
        $response = $request.GetResponse()
    } catch [System.Net.WebException] {
        $response = $_.Exception.Response
        if (-not $response) {
            throw "Service API not reachable at $($endpoint.Url) (is the keepalive service running?)"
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

function Get-UtkServiceStatus {
    # The running service's /status reply, or $null when no service answers.
    try {
        return Invoke-UtkApi -Path "/status"
    } catch {
        return $null
    }
}

function Get-UtkTrackerDevices {
    # Trackers connected to the running service; empty when no service answers.
    $columns = @("IP", "PeerPort", "TcpPort", "State", "TrackerSN", "Battery", "DeviceSN", "Hardware", "Firmware", "LastPoseAgeMs", "LastRecvAgeMs", "PoseStatus", "LastCommand")
    try {
        $reply = Invoke-UtkApi -Path "/devices"
    } catch {
        return
    }
    return @($reply.devices | Select-Object -Property $columns)
}

function Send-UtkTrackerCommand {
    # Sends power-off or identify to a tracker serial, a tracker IP, or "all". Throws on failure.
    param(
        [Parameter(Mandatory = $true)][ValidateSet("power-off", "identify")][string]$Command,
        [string]$Target = "all"
    )
    $target = if ([string]::IsNullOrWhiteSpace($Target)) { "all" } else { $Target.Trim() }
    Write-UtkLog -Level Section "Tracker $Command ($target)"
    try {
        $reply = Invoke-UtkApi -Method POST -Path "/trackers/$([uri]::EscapeDataString($target))/$Command"
    } catch {
        # "all" with no tracker connected has nothing to do; a named tracker that is not there is an error.
        if ($target -ne "all" -or $_.Exception.Message -notmatch 'no_connected_target$') {
            throw
        }
        Write-UtkLog "No trackers connected: nothing to send."
        return $null
    }
    Write-UtkLog "Sent $($reply.command) to: $(@($reply.sent) -join ', ')"
    return $reply
}
