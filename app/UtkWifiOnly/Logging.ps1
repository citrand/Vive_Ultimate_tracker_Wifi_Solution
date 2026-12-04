$script:LogWriter = $null
$script:LogPath = $null
$script:LastLogPath = $null
$script:Redactions = New-Object System.Collections.Generic.List[string]
# WiFi passwords show up in the tracker property dumps: "persist.horusd.wifi.only.pw=...".
# The value runs to ";" or the line end; "$(getprop ...)" templates are not values.
$script:SecretPattern = '(?i)(wifi\.only\.(pw|passwd)\s*=\s*)(?!\$\()[^;\r\n]+'
$script:ConsoleSink = {
    param([string]$Level, [string]$Message)
    switch ($Level) {
        "Section" { Write-Host ""; Write-Host "== $Message ==" }
        "Warn" { Write-Host "WARNING: $Message" -ForegroundColor Yellow }
        "Error" { Write-Host $Message -ForegroundColor Red }
        "Detail" { }
        default { Write-Host $Message }
    }
}
$script:LogSink = $script:ConsoleSink

function Set-UtkLogSink {
    <#
    .SYNOPSIS
    Where messages are shown besides the log file: a scriptblock taking (Level, Message),
    with Level one of Info, Section, Warn, Error, Detail. $null restores the console.
    #>
    param([scriptblock]$Sink)
    $script:LogSink = if ($Sink) { $Sink } else { $script:ConsoleSink }
}

function Hide-UtkSecrets {
    param([string]$Text)
    if (-not $Text) {
        return $Text
    }
    foreach ($secret in $script:Redactions) {
        $Text = $Text.Replace($secret, "***")
    }
    return [regex]::Replace($Text, $script:SecretPattern, '$1***', [System.Text.RegularExpressions.RegexOptions]::Multiline)
}

function Write-UtkLog {
    param(
        [AllowEmptyString()][string]$Message = "",
        [ValidateSet("Info", "Section", "Warn", "Error", "Detail")][string]$Level = "Info"
    )
    $Message = Hide-UtkSecrets $Message
    if ($script:LogWriter) {
        $tag = switch ($Level) { "Warn" { "WARN " } "Error" { "ERROR" } "Section" { "==   " } default { "     " } }
        $stamp = (Get-Date).ToString("HH:mm:ss.fff")
        $lines = @($Message -split "`r?`n")
        $script:LogWriter.WriteLine("$stamp $tag $($lines[0])")
        foreach ($line in ($lines | Select-Object -Skip 1)) {
            $script:LogWriter.WriteLine("                   $line")
        }
        $script:LogWriter.Flush()
    }
    & $script:LogSink $Level $Message
}

function Write-UtkTable {
    # A table, as Format-Table shows it, through the log.
    param([Parameter(ValueFromPipeline = $true)][object]$InputObject)
    begin { $items = New-Object System.Collections.Generic.List[object] }
    process { if ($null -ne $InputObject) { $items.Add($InputObject) } }
    end {
        if ($items.Count -gt 0) {
            $text = ($items | Format-Table -AutoSize | Out-String -Width 4096).Trim("`r", "`n")
            Write-UtkLog $text
        }
    }
}

function Invoke-UtkNative {
    <#
    .SYNOPSIS
    Runs a program and sends each output line (stdout and stderr) through the log.
    Returns the exit code.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        # Only into the log file, not the sink.
        [switch]$Quiet,
        # Also collects the raw output lines here (unmasked: never log them yourself).
        [System.Collections.Generic.List[string]]$Capture = $null
    )
    $level = if ($Quiet) { "Detail" } else { "Info" }
    # Windows PowerShell turns stderr lines into errors; with "Stop" the first one would end the call.
    $previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & $FilePath @ArgumentList 2>&1 | ForEach-Object {
            $line = "$_"
            if ($null -ne $Capture) { $Capture.Add($line) }
            Write-UtkLog -Message $line -Level $level
        }
        return $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
}

function Get-UtkLastLogPath {
    # The log file of the operation that ran last (or is running).
    if ($script:LogPath) {
        return $script:LogPath
    }
    return $script:LastLogPath
}

function Invoke-UtkOperation {
    <#
    .SYNOPSIS
    Runs one user-visible operation with its own log file in logs\app. Errors are logged with
    where they happened, then thrown again. Nested calls share the outer operation's log.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][scriptblock]$ScriptBlock,
        # Shown in the log header (never pass secrets here).
        [System.Collections.IDictionary]$Context = @{},
        # Values to replace with *** wherever they would be logged (e.g. a WiFi password).
        [string[]]$Secrets = @()
    )
    if ($script:LogWriter) {
        foreach ($secret in $Secrets) { if ($secret) { $script:Redactions.Add($secret) } }
        & $ScriptBlock
        return
    }
    $o = Get-UtkOptions
    New-Item -ItemType Directory -Force -Path $o.AppLogDir | Out-Null
    $safeName = $Name -replace '[^A-Za-z0-9_-]', '_'
    $path = Join-Path $o.AppLogDir ("app_{0}_{1}.log" -f (Get-Date -Format "yyyyMMdd_HHmmss_fff"), $safeName)
    Remove-UtkOldAppLogs -Keep ([Math]::Max(1, $o.AppLogKeep - 1))
    $script:LogWriter = New-Object System.IO.StreamWriter($path, $false, (New-Object System.Text.UTF8Encoding($true)))
    $script:LogPath = $path
    $script:Redactions.Clear()
    foreach ($secret in $Secrets) { if ($secret) { $script:Redactions.Add($secret) } }
    $started = Get-Date
    $failed = $false
    try {
        Write-UtkLog -Level Detail ("Operation {0} started {1} (pid {2}, PowerShell {3})" -f $Name, $started.ToString("s"), $PID, $PSVersionTable.PSVersion)
        foreach ($entry in $Context.GetEnumerator()) {
            Write-UtkLog -Level Detail ("  {0} = {1}" -f $entry.Key, $entry.Value)
        }
        & $ScriptBlock
    } catch {
        $failed = $true
        $record = $_
        Write-UtkLog -Level Detail ("Failed: {0}" -f $record.Exception.Message)
        if ($record.InvocationInfo -and $record.InvocationInfo.PositionMessage) {
            Write-UtkLog -Level Detail $record.InvocationInfo.PositionMessage
        }
        if ($record.ScriptStackTrace) {
            Write-UtkLog -Level Detail ("Stack:`n" + $record.ScriptStackTrace)
        }
        throw
    } finally {
        $seconds = [Math]::Round(((Get-Date) - $started).TotalSeconds, 1)
        $result = if ($failed) { "FAILED" } else { "finished" }
        try { Write-UtkLog -Level Detail "Operation $Name $result after $seconds s" } catch { }
        $script:LogWriter.Dispose()
        $script:LogWriter = $null
        $script:LastLogPath = $path
        $script:LogPath = $null
        $script:Redactions.Clear()
    }
}

function Remove-UtkOldAppLogs {
    param([int]$Keep)
    $o = $script:Options
    # app_*.log: one per operation. service_*.log: what a service start printed before it was
    # listening, normally removed right away; left over only when one was still held open.
    foreach ($filter in @("app_*.log", "service_*.log")) {
        $old = @(Get-ChildItem -LiteralPath $o.AppLogDir -Filter $filter -File -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending | Select-Object -Skip $Keep)
        foreach ($file in $old) {
            Remove-Item -LiteralPath $file.FullName -ErrorAction SilentlyContinue  # skips files still open
        }
    }
}
