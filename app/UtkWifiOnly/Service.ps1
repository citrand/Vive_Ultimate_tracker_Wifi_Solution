function Resolve-UtkPython {
    $o = Get-UtkOptions
    if ($o.Python) {
        return $o.Python
    }
    $bundled = Join-Path $env:USERPROFILE ".cache\codex-runtimes\codex-primary-runtime\dependencies\python\python.exe"
    if (Test-Path $bundled) {
        return $bundled
    }
    return "python"
}

function Initialize-UtkConfigFile {
    $o = Get-UtkOptions
    if (-not (Test-Path -LiteralPath $o.Config)) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $o.Config) | Out-Null
        Set-Content -LiteralPath $o.Config -Value "{}" -Encoding ASCII
        Write-UtkLog "Created empty service config: $($o.Config)"
    }
}

function Get-UtkServerSettings {
    # The service's effective settings (defaults + config), as the server itself computes them.
    if ($null -eq $script:ServerSettings) {
        $o = Get-UtkOptions
        Initialize-UtkConfigFile
        $previous = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            $text = & (Resolve-UtkPython) $o.ServerScript --config $o.Config --print-config 2>&1
            $exitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $previous
        }
        if ($exitCode -ne 0) {
            throw "Invalid service config: $((@($text) | ForEach-Object { "$_" }) -join ' ')"
        }
        $script:ServerSettings = (@($text) -join "`n") | ConvertFrom-Json
    }
    return $script:ServerSettings
}

function Get-UtkPortList {
    return @((Get-UtkServerSettings).ports | ForEach-Object { [int]$_ } | Where-Object { $_ -gt 0 })
}

function Get-UtkPowerShellExe {
    $pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
    if ($pwsh) {
        return $pwsh.Source
    }
    return "powershell.exe"
}

function Join-UtkProcessArguments {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)

    return (($Arguments | ForEach-Object {
        $text = [string]$_
        if ($text -match '[\s"]') {
            '"' + ($text -replace '"', '\"') + '"'
        } else {
            $text
        }
    }) -join " ")
}

function Get-UtkServiceState {
    $pidFile = (Get-UtkOptions).PidFile
    if (-not (Test-Path $pidFile)) {
        return $null
    }
    try {
        return Get-Content $pidFile -Raw | ConvertFrom-Json
    } catch {
        return $null
    }
}

function Get-UtkServiceProcess {
    $state = Get-UtkServiceState
    if ($state -and $state.pid) {
        $stateProcess = Get-CimInstance Win32_Process -Filter "ProcessId=$([int]$state.pid)" -ErrorAction SilentlyContinue
        if ($stateProcess -and $stateProcess.CommandLine -like "*utk_keepalive_server.py*") {
            return Get-Process -Id ([int]$stateProcess.ProcessId) -ErrorAction SilentlyContinue
        }
    }

    $fallback = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like "*utk_keepalive_server.py*" -and $_.Name -match "python" } |
        Select-Object -First 1
    if ($fallback) {
        return Get-Process -Id ([int]$fallback.ProcessId) -ErrorAction SilentlyContinue
    }
    return $null
}

function Show-UtkTrackerDevices {
    Write-UtkLog -Level Section "Tracker devices"
    $rows = @(Get-UtkTrackerDevices)
    if ($rows.Count -eq 0) {
        Write-UtkLog "No trackers connected."
        return
    }
    $rows | Write-UtkTable
}

function Show-UtkStatus {
    $status = Get-UtkServiceStatus
    if ($status) {
        # The running service describes itself; no process or socket scan needed.
        Write-UtkLog -Level Section "Keepalive service"
        Write-UtkLog "Running PID: $($status.pid)"
        Write-UtkLog "Started:     $($status.started_at) (up $([math]::Round([double]$status.uptime_seconds))s)"
        Write-UtkLog "Config:      $($status.config_file)"
        Write-UtkLog "Log:         $($status.log)"
        if ($status.stderr_log) {
            Write-UtkLog "Stderr:      $($status.stderr_log)"
        }
        Write-UtkLog "Debug log:   $($status.debug_log)"
        Write-UtkLog "Ports:       trackers $($status.binds.tracker) TCP $(@($status.ports.tracker_tcp) -join ','), UDP $($status.ports.tracker_udp_pose); control API $($status.binds.control_api):$($status.ports.control_api); HTTP API $($status.binds.http_api):$($status.ports.http_api)"
        Write-UtkLog "Pose output: $($status.pose_forward.format), $($status.pose_forward.burst_mode), route $($status.pose_forward.serial_route)"
        Show-UtkSteamVRDriver -Info $status.steamvr_driver
        Show-UtkTrackerDevices
        return
    }

    # No service answering: inspect from outside.
    Write-UtkLog -Level Section "Keepalive process"
    $state = Get-UtkServiceState
    $process = Get-UtkServiceProcess
    if ($process) {
        Write-UtkLog "Running PID: $($process.Id) (its HTTP API does not answer)"
        if ($state) {
            Write-UtkLog "Started: $($state.started)"
        }
        # Written by the service once it was listening; it names the service's log files.
        $runtime = Get-Content -LiteralPath (Get-UtkOptions).RuntimeFile -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json -ErrorAction SilentlyContinue
        if ($runtime -and [int]$runtime.pid -eq $process.Id) {
            Write-UtkLog "Log:     $($runtime.log)"
            Write-UtkLog "Stderr:  $($runtime.stderr_log)"
        }
    } else {
        Write-UtkLog "Not running."
        if ($state) {
            Write-UtkLog "Last PID: $($state.pid)"
        }
    }

    Write-UtkLog -Level Section "Tracker sockets"
    $portList = Get-UtkPortList
    $connections = @(Get-NetTCPConnection -ErrorAction SilentlyContinue |
        Where-Object {
            $_.LocalPort -in $portList -or
            $_.RemotePort -in $portList -or
            $_.RemoteAddress -like "192.168.137.*"
        } |
        Select-Object LocalAddress, LocalPort, RemoteAddress, RemotePort, State, OwningProcess)

    if ($connections.Count -gt 0) {
        $connections | Write-UtkTable
    } else {
        Write-UtkLog "No matching sockets."
    }
}

function Stop-UtkService {
    Write-UtkLog -Level Section "Stopping keepalive"
    $o = Get-UtkOptions
    # Ask the service to shut down cleanly; force-kill only what is still running after that.
    $stoppedThroughApi = $false
    try {
        $servicePid = [int](Invoke-UtkApi -Path "/status").pid
        [void](Invoke-UtkApi -Method POST -Path "/stop")
        $serviceProcess = Get-Process -Id $servicePid -ErrorAction SilentlyContinue
        if (-not $serviceProcess -or $serviceProcess.WaitForExit(5000)) {
            Write-UtkLog "Stopped PID $servicePid through the service API."
            $stoppedThroughApi = $true
        }
    } catch {
        Write-UtkLog -Level Detail "Service API stop not possible: $($_.Exception.Message)"
    }

    $processIds = New-Object System.Collections.Generic.HashSet[int]
    $process = Get-UtkServiceProcess
    if ($process) {
        [void]$processIds.Add([int]$process.Id)
    }

    Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like "*utk_keepalive_server.py*" } |
        ForEach-Object { [void]$processIds.Add([int]$_.ProcessId) }

    if ($processIds.Count -gt 0) {
        foreach ($processId in $processIds) {
            Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
            Write-UtkLog "Stopped PID $processId."
        }
    } elseif (-not $stoppedThroughApi) {
        Write-UtkLog "Keepalive was not running."
    }
    if (Test-Path $o.PidFile) {
        Remove-Item -LiteralPath $o.PidFile -Force
    }
}

# Server options added in debug mode: full logging, every frame unpaced, readable JSON poses.
$script:DebugServerArgs = @(
    "--debug-log", "--full-payload-hex", "--no-realtime", "--preview-bytes", "4096",
    "--forward-burst-mode", "all", "--pose-forward-format", "json", "--no-minimal-pose-json"
)

function Show-UtkSteamVRDriver {
    # What the service did to the SteamVR driver when it started (runtime file / status API).
    param([object]$Info)
    if (-not $Info) {
        Write-UtkLog "SteamVR:     not configured by the service (pose route set in the config)"
        return
    }
    $registration = switch ($Info.registration) {
        "already" { "registered" }
        "added" { "registered now" }
        "failed" { "NOT registered" }
        default { "not registered (driver not built)" }
    }
    $settings = if (-not $Info.settings_file) { "settings not written" } elseif ($Info.settings_changed) { "settings updated" } else { "settings unchanged" }
    $steamvr = if ($Info.steamvr_running) { "; SteamVR running" } else { "" }
    Write-UtkLog "SteamVR:     UDP $($Info.udp_port) ($($Info.port_reason)), $settings, $registration$steamvr"
    Write-UtkLog -Level Detail "SteamVR driver package: $($Info.package)"
    foreach ($path in @($Info.unregistered)) {
        if ($path) { Write-UtkLog "Unregistered another copy of the driver: $path" }
    }
    foreach ($message in @($Info.warnings)) {
        if ($message) { Write-UtkLog -Level Warn $message }
    }
}

function Get-UtkServiceCommand {
    # The Python command line that runs the service; settings come from the config file.
    # With the default pose route ("auto") the service also sets up and registers the SteamVR driver.
    # The service names, writes and cleans up its own logs (log_dir / log_keep_runs in the config).
    $o = Get-UtkOptions
    $arguments = @(
        $o.ServerScript,
        "--config", $o.Config,
        "--background"
    )
    if ($o.DebugLog) {
        $arguments += $script:DebugServerArgs
    }
    return [pscustomobject]@{ FilePath = (Resolve-UtkPython); Arguments = $arguments }
}

function Start-UtkService {
    $o = Get-UtkOptions
    $existing = Get-UtkServiceProcess
    if ($existing) {
        Write-UtkLog -Level Section "Keepalive"
        Write-UtkLog "Already running PID $($existing.Id). Reusing it."
        return
    }

    if (-not (Test-Path -LiteralPath $o.ServerScript)) {
        throw "Missing keepalive server: $($o.ServerScript)"
    }

    New-Item -ItemType Directory -Force -Path $o.ConfigDir, $o.AppLogDir | Out-Null
    # Until the service is listening its console output comes here: the reason when it fails to
    # start (bad config, busy port). After that it writes its own files and these stay empty.
    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss_fff"
    $launchOut = Join-Path $o.AppLogDir "service_$timestamp.stdout.log"
    $launchErr = Join-Path $o.AppLogDir "service_$timestamp.stderr.log"

    [void](Get-UtkServerSettings)  # fails here, with the reason, on a broken config
    $command = Get-UtkServiceCommand

    if ($o.StopViveTrackerServer) {
        # It holds the tracker ports when VIVE Hub runs.
        foreach ($vive in @(Get-Process ViveTrackerServer -ErrorAction SilentlyContinue)) {
            Stop-Process -Id $vive.Id -Force -ErrorAction SilentlyContinue
            Write-UtkLog "Stopped ViveTrackerServer (PID $($vive.Id))."
        }
    }

    Write-UtkLog -Level Section "Starting keepalive"
    Write-UtkLog "Python: $($command.FilePath)"
    Write-UtkLog "Config: $($o.Config)"
    if ($o.DebugLog) {
        Write-UtkLog "Debug log: enabled (detailed diagnostics, larger log)"
    }
    Write-UtkLog -Level Detail ("Command: " + (Join-UtkProcessArguments -Arguments (@($command.FilePath) + $command.Arguments)))

    $process = Start-Process -FilePath $command.FilePath -ArgumentList (Join-UtkProcessArguments -Arguments $command.Arguments) -RedirectStandardOutput $launchOut -RedirectStandardError $launchErr -WindowStyle Hidden -PassThru
    [void]$process.Handle  # keeps the handle, so ExitCode can be read after it exits
    $state = [ordered]@{
        pid = $process.Id
        started = (Get-Date).ToString("s")
        config = $o.Config
    }
    $state | ConvertTo-Json | Set-Content -Encoding ASCII -Path $o.PidFile

    # The service writes its runtime file once it has set up the SteamVR driver and is listening.
    $runtime = $null
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
        if ($process.HasExited) {
            $process.WaitForExit()  # lets the redirected output finish
            foreach ($file in @($launchErr, $launchOut)) {
                $text = (Get-Content -LiteralPath $file -Raw -ErrorAction SilentlyContinue)
                if ($text) {
                    Write-UtkLog -Level Error "Service output:`n$($text.TrimEnd())"
                }
                Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue  # now in this run's log
            }
            throw "Keepalive process exited early (exit code $($process.ExitCode))."
        }
        try {
            $candidate = Get-Content -LiteralPath $o.RuntimeFile -Raw -ErrorAction Stop | ConvertFrom-Json
            if ([int]$candidate.pid -eq $process.Id) {
                $runtime = $candidate
                break
            }
        } catch {
            # Not written yet.
        }
        Start-Sleep -Milliseconds 250
    }
    if (-not $runtime) {
        Write-UtkLog -Level Warn "The service is running but has not reported ready after 20 s. Its output so far: $launchErr"
    } else {
        Write-UtkLog "Log:    $($runtime.log)"
        Write-UtkLog "Stdout: $($runtime.stdout_log)"
        Write-UtkLog "Stderr: $($runtime.stderr_log)"
        Show-UtkSteamVRDriver -Info $runtime.steamvr_driver
        foreach ($file in @($launchOut, $launchErr)) {
            # Empty by now; one still held open is removed with the old operation logs later.
            $item = Get-Item -LiteralPath $file -ErrorAction SilentlyContinue
            if ($item -and $item.Length -eq 0) {
                Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue
            }
        }
    }

    $listening = @(Get-NetTCPConnection -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalPort -in (Get-UtkPortList) -and $_.State -eq "Listen" })
    if ($listening.Count -gt 0) {
        Write-UtkLog "Listening ports:"
        $listening | Select-Object LocalAddress, LocalPort, State, OwningProcess | Write-UtkTable
    } else {
        Write-UtkLog -Level Warn "Keepalive is running, but no tracker ports are listening yet. Check logs if the device cannot connect."
    }
}
