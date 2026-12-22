param(
    [string]$Exe = "target/release/meeting-recorder-windows.exe",
    [string]$Output = "synthetic-audio-results"
)
$ErrorActionPreference = "Stop"
$Exe = (Resolve-Path -LiteralPath $Exe).Path
New-Item -ItemType Directory -Force -Path $Output | Out-Null
$Output = (Resolve-Path -LiteralPath $Output).Path
# Budget commun : les anciennes attentes successives etaient de 10 + 30 s.
# Le premier chargement dans une VM neuve a depasse les 10 s sans lancer le GUI.
function Get-SyntheticStartupRemaining($Clock) {
    return [int][Math]::Max(0, 40000 - $Clock.ElapsedMilliseconds)
}

function Assert-SyntheticBinary($Exe, $Output, $Clock) {
    if ((Get-SyntheticStartupRemaining $Clock) -le 0) {
        throw "Synthetic startup budget exhausted; GUI launch refused"
    }
    $probe = Start-Process -FilePath $Exe -ArgumentList "--version" -PassThru -NoNewWindow `
        -RedirectStandardOutput (Join-Path $Output "version.log") `
        -RedirectStandardError (Join-Path $Output "version-stderr.log")
    $completed = $false
    $exitCode = $null
    try {
        $remaining = Get-SyntheticStartupRemaining $Clock
        if ($remaining -le 0 -or -not $probe.WaitForExit($remaining)) {
            Stop-Process -Id $probe.Id -Force
            throw "Synthetic version check exhausted the shared startup budget; GUI launch refused"
        }
        $completed = $true
        $exitCode = $probe.ExitCode
        $version = Get-Content -LiteralPath (Join-Path $Output "version.log")
        if ($exitCode -ne 0 -or ($version -join " ") -notmatch 'CI synthetic audio; hardware audio disabled on Windows') {
            throw "GUI refused: ci-audio binary required; hardware capture is forbidden (version exit $exitCode)"
        }
    } finally {
        @{ elapsedMilliseconds = $Clock.ElapsedMilliseconds; startupBudgetMilliseconds = 40000;
            completed = $completed; exitCode = $exitCode } | ConvertTo-Json |
            Set-Content -LiteralPath (Join-Path $Output "version-check.json") -Encoding utf8
        $probe.Dispose()
    }
}
$startupClock = [Diagnostics.Stopwatch]::StartNew()
Assert-SyntheticBinary $Exe $Output $startupClock
# --- Raw-tracks regression setup (before launch) ---
# Unknown Whisper model: models::ensure() errors before any download, so the
# transcription fails after the meeting audio/tracks/manifest are saved.
$ciAppName = "meeting-recorder-ci-audio"
$ciConfigDir = Join-Path $env:APPDATA $ciAppName
$ciConfigFile = Join-Path $ciConfigDir "config.toml"
$ciConfigDirExisted = Test-Path -LiteralPath $ciConfigDir
$ciConfigExisted = Test-Path -LiteralPath $ciConfigFile
$ciConfigBackup = $null
if ($ciConfigExisted) { $ciConfigBackup = [IO.File]::ReadAllText($ciConfigFile) }
$ciRootLines = @()
$ciTableLines = @()
if ($ciConfigExisted) {
    $inTable = $false
    foreach ($line in ($ciConfigBackup -split "`r?`n")) {
        if ($line.Trim().StartsWith("[")) { $inTable = $true }
        if ($inTable) { $ciTableLines += $line; continue }
        if ($line.Trim() -match '^model\s*=') { continue }
        $ciRootLines += $line
    }
}
New-Item -ItemType Directory -Force -Path $ciConfigDir | Out-Null
# Root keys first: config_value() only reads keys before the first table.
$ciConfigText = (@($ciRootLines) + 'model = "ci-missing-model"' + @($ciTableLines)) -join "`n"
[IO.File]::WriteAllText($ciConfigFile, $ciConfigText + "`n", [Text.UTF8Encoding]::new($false))
# Bogus speaker-model files at/above nemotron::ensure() minimum sizes: the
# load fails fast (non-fatal for voices) instead of downloading first.
$ciSeedCreated = @()
$ciNemotronDir = Join-Path $env:APPDATA "$ciAppName\models\nemotron-3-diarization"
$ciNemotronDirExisted = Test-Path -LiteralPath $ciNemotronDir
foreach ($seed in @(@{ Name = "model_quantized.onnx"; Bytes = 300000 }, @{ Name = "model_quantized.onnx_data"; Bytes = 120000000 })) {
    $seedPath = Join-Path $ciNemotronDir $seed.Name
    if (-not (Test-Path -LiteralPath $seedPath)) {
        New-Item -ItemType Directory -Force -Path $ciNemotronDir | Out-Null
        $stream = [IO.File]::Create($seedPath)
        try { $stream.SetLength($seed.Bytes) } finally { $stream.Dispose() }
        $ciSeedCreated += $seedPath
    }
}
# Snapshots: only directories created by this test are checked/cleaned below.
$ciMeetingsRoot = Join-Path ([Environment]::GetFolderPath("MyDocuments")) "Meetings"
$ciMeetingsBefore = @()
if (Test-Path -LiteralPath $ciMeetingsRoot) {
    $ciMeetingsBefore = @(Get-ChildItem -LiteralPath $ciMeetingsRoot -Directory | ForEach-Object { $_.FullName })
}
$ciStagingRoots = @(
    (Join-Path $env:LOCALAPPDATA "cache\$ciAppName"),
    (Join-Path $env:LOCALAPPDATA $ciAppName),
    (Join-Path $env:TEMP $ciAppName)
)
$ciStagingBefore = @()
foreach ($root in $ciStagingRoots) {
    if (Test-Path -LiteralPath $root) {
        $ciStagingBefore += @(Get-ChildItem -LiteralPath $root -Directory | ForEach-Object { $_.FullName })
    }
}
$ciRawTestMeeting = $null
Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class SyntheticWindow {
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out Rect rect);
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hwnd, uint message, IntPtr wparam, IntPtr lparam);
}
'@
# Software renderer makes a window-only capture possible without photographing
# the user's desktop. This script never sends keyboard/mouse events globally.
$env:GDK_BACKEND = "win32"
$env:GSK_RENDERER = "cairo"
if ((Get-SyntheticStartupRemaining $startupClock) -le 0) { throw "Synthetic startup budget exhausted; GUI launch refused" }
$process = Start-Process -FilePath $Exe -PassThru -NoNewWindow `
    -RedirectStandardOutput (Join-Path $Output "stdout.log") `
    -RedirectStandardError (Join-Path $Output "stderr.log")
$pipe = $null
$reader = $null
try {
    do {
        if ((Get-SyntheticStartupRemaining $startupClock) -le 0) { throw "Synthetic GUI startup budget exhausted" }
        $process.Refresh()
        if ($process.HasExited) { throw "Synthetic GUI exited with code $($process.ExitCode)" }
        if ($process.MainWindowHandle -ne [IntPtr]::Zero) { break }
        Start-Sleep -Milliseconds 100
    } while ((Get-SyntheticStartupRemaining $startupClock) -gt 0)
    if ($process.MainWindowHandle -eq [IntPtr]::Zero) { throw "Synthetic GUI did not create a window" }
    # The CI binary has a separate application ID, settings, and pipe. Never
    # connect to the production recorder, even if it is already running.
    $pipe = [System.IO.Pipes.NamedPipeClientStream]::new(".", "meeting-recorder-windows-ci-audio", [System.IO.Pipes.PipeDirection]::InOut)
    $pipe.Connect(5000)
    $reader = [System.IO.StreamReader]::new($pipe)
    $pending = $reader.ReadLineAsync()
    if (-not $pending.Wait(5000)) { throw "Synthetic IPC status timed out" }
    $status = $pending.Result | ConvertFrom-Json
    if ($status.state -ne "idle") { throw "Expected an idle synthetic recorder" }
    $pending.Result | Set-Content -LiteralPath (Join-Path $Output "status.json") -Encoding utf8
    Start-Sleep -Milliseconds 500
    $rect = [SyntheticWindow+Rect]::new()
    if (-not [SyntheticWindow]::GetWindowRect($process.MainWindowHandle, [ref]$rect)) { throw "Cannot read test window bounds" }
    $width = $rect.Right - $rect.Left
    $height = $rect.Bottom - $rect.Top
    if ($width -le 100 -or $height -le 100) { throw "Test window has invalid bounds" }
    $bitmap = [System.Drawing.Bitmap]::new($width, $height)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $hdc = $graphics.GetHdc()
        try {
            if (-not [SyntheticWindow]::PrintWindow($process.MainWindowHandle, $hdc, 2)) { throw "Window-only rendering capture failed" }
        } finally { $graphics.ReleaseHdc($hdc) }
        $colors = [System.Collections.Generic.HashSet[int]]::new()
        for ($y = 0; $y -lt $height; $y += 10) {
            for ($x = 0; $x -lt $width; $x += 10) { [void]$colors.Add($bitmap.GetPixel($x, $y).ToArgb()) }
        }
        $bitmap.Save((Join-Path $Output "window.png"), [System.Drawing.Imaging.ImageFormat]::Png)
        if ($colors.Count -lt 10) { throw "Window capture is blank; render validation is incomplete" }
        # A bounded copy of this test window is also available through logs
        # when an audit environment cannot download the artifact redirect.
        $png = [IO.File]::ReadAllBytes((Join-Path $Output "window.png"))
        if ($png.Length -le 131072) {
            $encoded = [Convert]::ToBase64String($png)
            for ($offset = 0; $offset -lt $encoded.Length; $offset += 512) {
                $part = $encoded.Substring($offset, [Math]::Min(512, $encoded.Length - $offset))
                Write-Output "[ci] WINDOW_PNG_BASE64=$part"
            }
        } else { Write-Output "[ci] Window image exceeds inline limit; use synthetic-audio-results artifact" }
    } finally { $graphics.Dispose(); $bitmap.Dispose() }
    Write-Output "Synthetic GUI and isolated IPC rendered successfully; no hardware audio endpoint opened"
    # --- Raw-tracks regression: a failed transcription must not leave the
    # staging folder behind once the meeting itself is saved. ---
    $ciTitle = "CI raw tracks check"
    $ciBytes = [Text.Encoding]::UTF8.GetBytes("start $ciTitle`n")
    $pipe.Write($ciBytes, 0, $ciBytes.Length); $pipe.Flush()
    $ciDeadline = [DateTime]::UtcNow.AddSeconds(15)
    $ciRecording = $false
    $ciPending = $reader.ReadLineAsync()
    while (-not $ciRecording -and [DateTime]::UtcNow -lt $ciDeadline) {
        if (-not $ciPending.Wait(2000)) { continue }
        $ciLine = $ciPending.Result
        if ($null -eq $ciLine) { throw "Synthetic recorder closed the pipe before the expected state" }
        if ($ciLine) {
            $ciStatus = $ciLine | ConvertFrom-Json
            if ($ciStatus.state -eq "recording") { $ciRecording = $true }
        }
        if (-not $ciRecording) { $ciPending = $reader.ReadLineAsync() }
    }
    if (-not $ciRecording) { throw "Synthetic recorder did not enter recording state after start command" }
    # Keep reading while recording: status lines come every 50 ms, and the app
    # disconnects a client whose four-line queue is full.
    $ciDeadline = [DateTime]::UtcNow.AddSeconds(3)
    while ([DateTime]::UtcNow -lt $ciDeadline) {
        $ciPending = $reader.ReadLineAsync()
        if (-not $ciPending.Wait(5000)) { throw "Synthetic recorder stopped sending its status while recording" }
        if ($null -eq $ciPending.Result) { throw "Synthetic recorder closed the pipe while recording" }
    }
    $ciBytes = [Text.Encoding]::UTF8.GetBytes("stop`n")
    $pipe.Write($ciBytes, 0, $ciBytes.Length); $pipe.Flush()
    $ciDeadline = [DateTime]::UtcNow.AddSeconds(180)
    $ciDone = $false
    $ciPending = $reader.ReadLineAsync()
    while (-not $ciDone -and [DateTime]::UtcNow -lt $ciDeadline) {
        if (-not $ciPending.Wait(5000)) {
            $process.Refresh()
            if ($process.HasExited) { throw "Synthetic GUI exited with code $($process.ExitCode) while stopping" }
            continue
        }
        $ciLine = $ciPending.Result
        if ($null -eq $ciLine) { throw "Synthetic recorder closed the pipe before the expected state" }
        if ($ciLine) {
            $ciStatus = $ciLine | ConvertFrom-Json
            if ($ciStatus.state -eq "done") { $ciDone = $true }
        }
        if (-not $ciDone) { $ciPending = $reader.ReadLineAsync() }
    }
    if (-not $ciDone) { throw "Synthetic recording did not reach done state within the bounded wait after stop" }
    $ciRawTestMeeting = @(Get-ChildItem -LiteralPath $ciMeetingsRoot -Directory | Where-Object { $ciMeetingsBefore -notcontains $_.FullName }) | Select-Object -First 1
    if (-not $ciRawTestMeeting) { throw "No new meeting folder created under $ciMeetingsRoot" }
    $ciMeetingDir = $ciRawTestMeeting.FullName
    # Without a failed transcription, this check would prove nothing.
    if (Test-Path -LiteralPath (Join-Path $ciMeetingDir "transcript.md")) {
        throw "The transcription succeeded although the test needs it to fail"
    }
    foreach ($relative in @("audio.ogg", ".tracks\mic.ogg", ".tracks\computer.ogg")) {
        $target = Join-Path $ciMeetingDir $relative
        if (-not (Test-Path -LiteralPath $target) -or (Get-Item -LiteralPath $target).Length -le 0) {
            throw "Saved meeting is missing a non-empty $relative : $target"
        }
    }
    $ciManifest = Get-ChildItem -LiteralPath $ciMeetingDir -Filter "*.meeting-recorder" -File | Select-Object -First 1
    if (-not $ciManifest -or $ciManifest.Length -le 0) { throw "Saved meeting has no non-empty manifest (*.meeting-recorder)" }
    $ciLeftovers = @()
    foreach ($root in $ciStagingRoots) {
        if (Test-Path -LiteralPath $root) {
            $ciLeftovers += @(Get-ChildItem -LiteralPath $root -Directory | Where-Object { $ciStagingBefore -notcontains $_.FullName } | ForEach-Object { $_.FullName })
        }
    }
    if ($ciLeftovers.Count -gt 0) {
        throw "Raw staging folder still exists after the meeting was saved ($($ciLeftovers -join '; ')): unfinished_recordings would offer this already-saved meeting again at next startup"
    }
    Write-Output "Raw-tracks regression check passed: meeting saved and staging removed despite failed transcription"
} finally {
    if ($reader) { $reader.Dispose() }
    elseif ($pipe) { $pipe.Dispose() }
    $process.Refresh()
    if (-not $process.HasExited) {
        [void][SyntheticWindow]::PostMessage($process.MainWindowHandle, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
        if (-not $process.WaitForExit(5000)) { Stop-Process -Id $process.Id -Force }
    }
    $process.Dispose()
    # Clean only what this test created; restore the prior config if any.
    if ($ciRawTestMeeting) { Remove-Item -LiteralPath $ciRawTestMeeting.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    foreach ($root in $ciStagingRoots) {
        if (Test-Path -LiteralPath $root) {
            Get-ChildItem -LiteralPath $root -Directory | Where-Object { $ciStagingBefore -notcontains $_.FullName } | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
    foreach ($seedPath in $ciSeedCreated) { Remove-Item -LiteralPath $seedPath -Force -ErrorAction SilentlyContinue }
    if (-not $ciNemotronDirExisted -and (Test-Path -LiteralPath $ciNemotronDir) -and -not (Get-ChildItem -LiteralPath $ciNemotronDir -Force)) { Remove-Item -LiteralPath $ciNemotronDir -Force -ErrorAction SilentlyContinue }
    if ($ciConfigExisted) {
        [IO.File]::WriteAllText($ciConfigFile, $ciConfigBackup, [Text.UTF8Encoding]::new($false))
    } else {
        Remove-Item -LiteralPath $ciConfigFile -Force -ErrorAction SilentlyContinue
        if (-not $ciConfigDirExisted -and (Test-Path -LiteralPath $ciConfigDir) -and -not (Get-ChildItem -LiteralPath $ciConfigDir -Force)) { Remove-Item -LiteralPath $ciConfigDir -Force -ErrorAction SilentlyContinue }
    }
}
