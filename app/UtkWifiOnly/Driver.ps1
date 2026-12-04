# Firewall rule and the SteamVR driver package (built here, or the bundled one). The service itself writes the driver's settings and
# registers it with SteamVR when it starts (server\steamvr_driver_setup.py).

function Install-UtkFirewallRule {
    # Inbound rules for the tracker ports. Needs Administrator.
    Write-UtkLog -Level Section "Firewall"
    $settings = Get-UtkServerSettings
    $ports = @($settings.ports) -join ","
    $udpPosePort = [int]$settings.udp_pose_port
    $ruleName = "UTK WiFi-only ports $ports"
    $existingTcp = Get-NetFirewallRule -DisplayName "$ruleName TCP" -ErrorAction SilentlyContinue
    $existingUdp = if ($udpPosePort -gt 0) { Get-NetFirewallRule -DisplayName "$ruleName UDP $udpPosePort" -ErrorAction SilentlyContinue } else { $true }
    if ($existingTcp -and $existingUdp) {
        Write-UtkLog "Firewall rule already exists: $ruleName"
        return
    }

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw "Creating the firewall rule needs Administrator. Run this from an elevated PowerShell."
    }

    if (-not $existingTcp) {
        New-UtkFirewallRule -DisplayName "$ruleName TCP" -Protocol TCP -LocalPort @($settings.ports)
    }
    if ($udpPosePort -gt 0 -and -not $existingUdp) {
        New-UtkFirewallRule -DisplayName "$ruleName UDP $udpPosePort" -Protocol UDP -LocalPort @($udpPosePort)
    }
    Write-UtkLog "Created firewall rule: $ruleName"
}

function New-UtkFirewallRule {
    param([string]$DisplayName, [string]$Protocol, [object[]]$LocalPort)
    try {
        New-NetFirewallRule -DisplayName $DisplayName -Direction Inbound -Action Allow -Protocol $Protocol -LocalPort $LocalPort -Profile Any | Out-Null
    } catch {
        # Windows can report an error ("the object is referenced by another object") although
        # it created the rule: only a rule that is not there counts as a failure.
        if (-not (Get-NetFirewallRule -DisplayName $DisplayName -ErrorAction SilentlyContinue)) {
            throw
        }
        Write-UtkLog -Level Warn "Windows reported an error but created the rule ${DisplayName}: $($_.Exception.Message.Trim())"
    }
}

function Get-UtkDriverBuildId {
    # The source id a package was built from (driver_build_id.txt), or "" when unknown.
    param([string]$Package)
    $file = Join-Path $Package "driver_build_id.txt"
    if (Test-Path -LiteralPath $file) {
        return (Get-Content -LiteralPath $file -Raw).Trim()
    }
    return ""
}

function Test-UtkDriverBuildTools {
    # True when this PC can build the driver: the OpenVR SDK plus Visual C++ or CMake.
    $o = Get-UtkOptions
    if (-not (Test-Path -LiteralPath (Join-Path $o.RootDir "external\openvr\headers\openvr_driver.h"))) {
        return $false
    }
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path -LiteralPath $vswhere) {
        $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        if ($vs) {
            return $true
        }
    }
    return [bool](Get-Command cmake -ErrorAction SilentlyContinue)
}

function Install-UtkBundledDriver {
    # Puts the driver shipped in the repository where the service registers it from: the
    # bundled DLL with the manifest and resources from the sources (as a build would).
    $o = Get-UtkOptions
    if (Test-Path -LiteralPath $o.DriverPackage) {
        Remove-Item -LiteralPath $o.DriverPackage -Recurse -Force
    }
    $bin = Join-Path $o.DriverPackage "bin\win64"
    New-Item -ItemType Directory -Force -Path $bin | Out-Null
    Copy-Item -LiteralPath (Join-Path $o.DriverDir "driver.vrdrivermanifest") -Destination $o.DriverPackage
    Copy-Item -LiteralPath (Join-Path $o.DriverDir "resources") -Destination $o.DriverPackage -Recurse
    Copy-Item -LiteralPath (Join-Path $o.DriverPrebuilt "bin\win64\driver_utk_wifi_tracker.dll") -Destination $bin
    Copy-Item -LiteralPath (Join-Path $o.DriverPrebuilt "driver_build_id.txt") -Destination $o.DriverPackage
    Write-UtkLog "Installed the bundled driver ($(Get-UtkDriverBuildId $o.DriverPrebuilt)): $($o.DriverPackage)"
}

function Build-UtkSteamVRDriver {
    <#
    .SYNOPSIS
    Makes the SteamVR driver package the service registers (steamvr_driver\build\utk_wifi_tracker)
    match the driver sources: it copies the bundled driver when that one matches, and otherwise
    builds it. Without build tools the bundled driver is used as it is. -Force always builds.
    Skipped while SteamVR runs, since it keeps the DLL loaded.
    #>
    param([switch]$Force)
    $o = Get-UtkOptions
    Write-UtkLog -Level Section "SteamVR driver build"

    $dll = Join-Path $o.DriverPackage "bin\win64\driver_utk_wifi_tracker.dll"
    $sourceIdScript = Join-Path $o.DriverDir "driver_source_id.ps1"
    $sourceId = $null
    if (Test-Path -LiteralPath $sourceIdScript) {
        try { $sourceId = [string](& $sourceIdScript -DriverDir $o.DriverDir) } catch { $sourceId = $null }
    }
    $installedId = Get-UtkDriverBuildId $o.DriverPackage
    $hasPrebuilt = Test-Path -LiteralPath (Join-Path $o.DriverPrebuilt "bin\win64\driver_utk_wifi_tracker.dll")
    $prebuiltId = if ($hasPrebuilt) { Get-UtkDriverBuildId $o.DriverPrebuilt } else { "" }

    $reason = $null
    if ($Force) {
        $reason = "requested (-Force)"
    } elseif (-not (Test-Path -LiteralPath $dll)) {
        $reason = "no driver installed yet"
    } elseif ($sourceId -and $installedId -ne $sourceId) {
        $reason = "the installed driver is out of date (installed: $(if ($installedId) { $installedId } else { 'unknown' }), sources: $sourceId)"
    }
    if (-not $reason) {
        Write-UtkLog "Up to date ($installedId): $($o.DriverPackage)"
        return
    }
    if (-not $Force -and (Test-Path -LiteralPath $dll) -and $installedId -and $installedId -eq $prebuiltId -and -not (Test-UtkDriverBuildTools)) {
        # Already the bundled driver, and this PC cannot build a newer one.
        Write-UtkLog -Level Warn "Using the bundled driver ($installedId), which was not built from these driver sources ($sourceId); this PC has no build tools to build them."
        return
    }
    Write-UtkLog "Updating: $reason."

    if ((Test-Path -LiteralPath $dll) -and @(Get-Process vrserver -ErrorAction SilentlyContinue).Count -gt 0) {
        Write-UtkLog -Level Warn "SteamVR is running and keeps the driver loaded, so it was not updated. Close SteamVR and run this again."
        return
    }

    if (-not $Force -and $hasPrebuilt -and $sourceId -and $prebuiltId -eq $sourceId) {
        # The bundled driver is built from these sources: no need to build.
        Install-UtkBundledDriver
    } elseif (Test-UtkDriverBuildTools) {
        if (-not (Test-Path -LiteralPath $o.DriverBuildScript)) {
            throw "The driver build script is missing: $($o.DriverBuildScript)"
        }
        $exitCode = Invoke-UtkNative -FilePath (Get-UtkPowerShellExe) -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $o.DriverBuildScript, "-BuildDir", $o.DriverBuildDir)
        if ($exitCode -ne 0) {
            throw "The SteamVR driver build failed (exit code $exitCode); the previous driver, if any, is kept."
        }
        Write-UtkLog "Built: $($o.DriverPackage)"
    } elseif ($hasPrebuilt) {
        Write-UtkLog "No build tools on this PC (Visual Studio C++ or CMake, and the OpenVR SDK): using the bundled driver."
        if ($sourceId -and $prebuiltId -ne $sourceId) {
            Write-UtkLog -Level Warn "The bundled driver ($(if ($prebuiltId) { $prebuiltId } else { 'unknown' })) was not built from these driver sources ($sourceId); changes to the sources are not in it."
        }
        Install-UtkBundledDriver
    } else {
        throw "No bundled driver ($($o.DriverPrebuilt)) and no build tools on this PC, so there is no SteamVR driver to use."
    }
    if (Get-UtkServiceStatus) {
        # The new package has the default driver settings; the service writes its own on start.
        Write-UtkLog -Level Warn "The service is running: restart it so it writes its settings into the new driver."
    }
}
