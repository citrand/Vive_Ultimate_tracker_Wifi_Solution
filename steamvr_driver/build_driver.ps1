param(
    [string]$BuildDir = "$PSScriptRoot\build",
    [string]$OpenVrRoot = "$PSScriptRoot\..\external\openvr",
    [switch]$Release = $true,
    # Also copy the built DLL to prebuilt\, the driver shipped in the
    # repository for PCs without build tools. Do this whenever the driver sources change.
    [switch]$UpdatePrebuilt
)

$ErrorActionPreference = "Stop"

$openVrHeader = Join-Path $OpenVrRoot "headers\openvr_driver.h"
if (-not (Test-Path -LiteralPath $openVrHeader)) {
    throw "OpenVR SDK header was not found: $openVrHeader. Put the Valve OpenVR SDK under external\openvr, or rerun with -OpenVrRoot <path-to-openvr>."
}

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vsPath = $null
$generator = $null
if (Test-Path $vswhere) {
    $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -format json | ConvertFrom-Json | Select-Object -First 1
    if ($vs) {
        $vsPath = $vs.installationPath
        # Build with this Visual Studio, also when an older one is installed next to it.
        $generator = switch ([int]($vs.installationVersion -split '\.')[0]) {
            16 { "Visual Studio 16 2019" }
            17 { "Visual Studio 17 2022" }
            18 { "Visual Studio 18 2026" }
            default { $null }  # newer: let CMake pick its default
        }
    }
}

$cmake = "cmake"
if ($vsPath) {
    $vsCmake = Join-Path $vsPath "Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe"
    if (Test-Path $vsCmake) {
        $cmake = $vsCmake
    }
}

$config = if ($Release) { "Release" } else { "Debug" }
$buildId = & (Join-Path $PSScriptRoot "driver_source_id.ps1") -DriverDir $PSScriptRoot

function Invoke-CMake {
    # Runs cmake with the Visual Studio environment when there is one. Returns the exit code.
    param([string[]]$Arguments)
    $quoted = ($Arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + $_ + '"' } else { $_ } }) -join " "
    if ($vsPath) {
        $devCmd = Join-Path $vsPath "Common7\Tools\VsDevCmd.bat"
        # VsDevCmd looks for vswhere.exe on PATH.
        $installer = Split-Path -Parent $vswhere
        cmd /c "set `"PATH=$installer;%PATH%`" && call `"$devCmd`" -arch=x64 -host_arch=x64 >nul && `"$cmake`" $quoted" | Out-Host
    } else {
        & $cmake @Arguments | Out-Host
    }
    return $LASTEXITCODE
}

function Clear-CMakeCache {
    # The cache remembers the source folder and the generator (Visual Studio version) it was
    # made with; CMake refuses to reuse it for another. Built files stay.
    Remove-Item -LiteralPath (Join-Path $BuildDir "CMakeCache.txt") -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $BuildDir "CMakeFiles") -Recurse -Force -ErrorAction SilentlyContinue
}

function Get-CacheValue {
    param([string]$Name)
    $line = Select-String -LiteralPath $cacheFile -Pattern "^$Name`:[A-Z]+=(.*)$" | Select-Object -First 1
    if ($line) { return $line.Matches[0].Groups[1].Value.TrimEnd("/") }
    return ""
}

function ConvertTo-CMakePath {
    param([string]$Path)
    return [System.IO.Path]::GetFullPath($Path).TrimEnd("\").Replace("\", "/")
}

$cacheFile = Join-Path $BuildDir "CMakeCache.txt"
if (Test-Path -LiteralPath $cacheFile) {
    $stale = $null
    $cachedSource = Get-CacheValue "CMAKE_HOME_DIRECTORY"
    if ($cachedSource -ne (ConvertTo-CMakePath $PSScriptRoot)) {
        $stale = "was made for the sources in $cachedSource"
    } elseif ($generator -and (Get-CacheValue "CMAKE_GENERATOR") -ne $generator) {
        $stale = "was made with $(Get-CacheValue 'CMAKE_GENERATOR'), not $generator"
    } elseif ($vsPath -and $generator -and (Get-CacheValue "CMAKE_GENERATOR_INSTANCE") -ne (ConvertTo-CMakePath $vsPath)) {
        $stale = "was made with the Visual Studio in $(Get-CacheValue 'CMAKE_GENERATOR_INSTANCE')"
    }
    if ($stale) {
        Write-Host "The CMake cache $stale; starting a fresh one."
        Clear-CMakeCache
    }
}

$configure = @("-S", $PSScriptRoot, "-B", $BuildDir, "-A", "x64", "-DOPENVR_ROOT=$OpenVrRoot", "-DUTK_DRIVER_BUILD_ID=$buildId")
if ($generator) {
    $configure += @("-G", $generator, "-DCMAKE_GENERATOR_INSTANCE=$(ConvertTo-CMakePath $vsPath)")
}
$code = Invoke-CMake $configure
if ($code -ne 0 -and (Test-Path -LiteralPath $cacheFile)) {
    # For example another Visual Studio version than the cache was made with.
    Write-Host "CMake configure failed with the existing cache; retrying with a fresh one."
    Clear-CMakeCache
    $code = Invoke-CMake $configure
}
if ($code -ne 0) {
    throw "CMake configure failed with exit code $code"
}
$code = Invoke-CMake @("--build", $BuildDir, "--config", $config)
if ($code -ne 0) {
    throw "Build failed with exit code $code"
}

$package = Join-Path $BuildDir "utk_wifi_tracker"
# Written only after a successful build: the app treats a package whose id differs
# from the sources (or that has no id) as out of date.
Set-Content -LiteralPath (Join-Path $package "driver_build_id.txt") -Value $buildId -Encoding ASCII
Write-Host "Built SteamVR driver package: $package (build id $buildId)"

if ($UpdatePrebuilt) {
    # Only the DLL and its id: the app takes the manifest and resources from the sources
    # when it installs the bundled driver.
    $prebuilt = Join-Path $PSScriptRoot "prebuilt"
    New-Item -ItemType Directory -Force -Path (Join-Path $prebuilt "bin\win64") | Out-Null
    Copy-Item -LiteralPath (Join-Path $package "bin\win64\driver_utk_wifi_tracker.dll") -Destination (Join-Path $prebuilt "bin\win64") -Force
    Set-Content -LiteralPath (Join-Path $prebuilt "driver_build_id.txt") -Value $buildId -Encoding ASCII
    Write-Host "Updated the bundled driver: $prebuilt (build id $buildId)"
}
