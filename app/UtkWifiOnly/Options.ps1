function Set-UtkOptions {
    <#
    .SYNOPSIS
    Sets what the other functions work with. Call once before using them.
    #>
    param(
        # Service settings (JSON). Default: configs\server.json, created empty when missing.
        [string]$Config = "",
        [string]$Python = "",
        # adb.exe to use for the tracker. Default: "adb" from PATH.
        [string]$Adb = "",
        [switch]$StopViveTrackerServer,
        # Detailed service and driver diagnostics (bigger logs, unpaced JSON pose output).
        [switch]$DebugLog,
        # Operation logs kept in logs\app. The service keeps its own logs (log_keep_runs in its config).
        [int]$AppLogKeep = 50
    )
    $root = $script:RootDir
    $configDir = Join-Path $root "configs"
    if (-not $Config) {
        $Config = Join-Path $configDir "server.json"
    }
    $Config = [System.IO.Path]::GetFullPath($Config)
    $driverDir = Join-Path $root "steamvr_driver"
    $buildDir = Join-Path $driverDir "build"
    $script:Options = [pscustomobject]@{
        Config = $Config
        Python = $Python
        Adb = $Adb
        StopViveTrackerServer = [bool]$StopViveTrackerServer
        DebugLog = [bool]$DebugLog
        AppLogKeep = $AppLogKeep
        RootDir = $root
        ConfigDir = $configDir
        AppLogDir = Join-Path $root "logs\app"
        PidFile = Join-Path $configDir "keepalive_process.json"
        # Written by the running service (pid, API address, key file); removed when it exits.
        RuntimeFile = Join-Path (Split-Path -Parent $Config) "server.runtime.json"
        ServerScript = Join-Path $root "server\utk_keepalive_server.py"
        DriverDir = $driverDir
        DriverBuildScript = Join-Path $driverDir "build_driver.ps1"
        DriverBuildDir = $buildDir
        DriverPackage = Join-Path $buildDir "utk_wifi_tracker"
        # The driver DLL shipped in the repository, for PCs without build tools.
        DriverPrebuilt = Join-Path $driverDir "prebuilt"
    }
    $script:ServerSettings = $null
    Move-UtkLegacyState
}

function Get-UtkOptions {
    if ($null -eq $script:Options) {
        Set-UtkOptions
    }
    return $script:Options
}

function Move-UtkLegacyState {
    # One-time move of service state written by older versions to configs\.
    $o = $script:Options
    $legacyPath = Join-Path $o.RootDir "backups\utk_wifi_only_app\keepalive_process.json"
    if ((Test-Path -LiteralPath $legacyPath) -and -not (Test-Path -LiteralPath $o.PidFile)) {
        New-Item -ItemType Directory -Force -Path $o.ConfigDir | Out-Null
        Move-Item -LiteralPath $legacyPath -Destination $o.PidFile
    }
}
