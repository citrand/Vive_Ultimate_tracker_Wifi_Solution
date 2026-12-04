param(
    [string]$DriverDir = $PSScriptRoot
)

# Prints a short id of the driver sources. build_driver.ps1 bakes it into the DLL and
# writes it to <package>\driver_build_id.txt; the app rebuilds the driver when the
# installed id differs from the sources. Line endings are normalized so a checkout
# with different autocrlf settings gives the same id.
# resources\settings\default.vrsettings is left out: the service writes the installed copy on every start.

$ErrorActionPreference = "Stop"

$root = (Resolve-Path -LiteralPath $DriverDir).Path
$files = @(
    Get-ChildItem -LiteralPath (Join-Path $root "src") -File -Recurse
    Get-ChildItem -LiteralPath (Join-Path $root "resources") -File -Recurse
    Get-Item -LiteralPath (Join-Path $root "CMakeLists.txt")
    Get-Item -LiteralPath (Join-Path $root "driver.vrdrivermanifest")
) | Where-Object { $_.FullName -notlike "*\resources\settings\default.vrsettings" }

$textExtensions = @(".cpp", ".h", ".txt", ".json", ".vrdrivermanifest", ".vrresources", ".mtl", ".obj")
$byPath = @{}
foreach ($file in $files) {
    $byPath[$file.FullName.Substring($root.Length).TrimStart("\").Replace("\", "/").ToLowerInvariant()] = $file
}
# Ordinal sort: Windows PowerShell and PowerShell 7 must produce the same id.
$paths = [string[]]@($byPath.Keys)
[Array]::Sort($paths, [System.StringComparer]::Ordinal)
$sha = [System.Security.Cryptography.SHA256]::Create()
$stream = [System.IO.MemoryStream]::new()
foreach ($relative in $paths) {
    $file = $byPath[$relative]
    $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
    if ($textExtensions -contains $file.Extension.ToLowerInvariant()) {
        $text = [System.Text.Encoding]::UTF8.GetString($bytes).Replace("`r`n", "`n")
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
    }
    $header = [System.Text.Encoding]::UTF8.GetBytes("$relative`n$($bytes.Length)`n")
    $stream.Write($header, 0, $header.Length)
    $stream.Write($bytes, 0, $bytes.Length)
}
$hash = $sha.ComputeHash($stream.ToArray())
-join ($hash[0..7] | ForEach-Object { $_.ToString("x2") })
