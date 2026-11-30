$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$srcDir = Join-Path $repoRoot 'src'

Add-Type -Path (Join-Path $srcDir 'DisplayHdr.cs')
. (Join-Path $srcDir 'ParsecAutoHdr.ps1')

# 1. Lifecycle: duplicate events, distinct overlapping IDs, debounce, reconnect
$s = New-Lifecycle
$a = '[I 2026-01-15 19:38:23] Alice#1001 connected.'
$b = '[I 2026-01-15 19:38:24] Bob#2002 connected.'
$ad = '[I 2026-01-15 19:39:40] Alice#1001 disconnected.'
$bd = '[I 2026-01-15 19:39:41] Bob#2002 disconnected.'
Update-Lifecycle $s @('[D 2026-01-15 19:38:23] IPC AS Client Connected.', $a, $a, $b, $ad) 1
if ($s.Clients.Count -ne 1 -or (Test-Idle $s 30 10)) { throw 'Overlap or duplicate test failed.' }
Update-Lifecycle $s @($bd) 2
Update-Lifecycle $s @($bd) 3
if ((Test-Idle $s 11 10) -or -not (Test-Idle $s 13 10)) { throw 'Debounce test failed.' }
Update-Lifecycle $s @($a) 5
if (Test-Idle $s 30 10) { throw 'Reconnect test failed.' }

# 2. Pre-write fast disconnect must not leak $cycled = $true
$fast = New-Lifecycle
Update-Lifecycle $fast @($a) 1
$cycled = $false
$writes = @{ Count = 0 }
$r1 = Invoke-ConnectDecision $fast $true ([ref]$cycled) $false $true $true { Update-Lifecycle $fast @($ad) 1.1 } { $writes.Count++ }
if ($r1 -ne 'DisconnectedBeforeWrite' -or $cycled -or $writes.Count -ne 0) { throw 'Fast-disconnect pre-write test failed.' }
Update-Lifecycle $fast @($a) 4
$r2 = Invoke-ConnectDecision $fast $true ([ref]$cycled) $false $true $true { } { $writes.Count++ }
if ($r2 -ne 'SwitchedOff' -or -not $cycled -or $writes.Count -ne 1) { throw 'Post-fast-disconnect reconnect test failed.' }

# 3. Same-account concurrency heartbeat & metrics_host.json deferral
$same = New-Lifecycle
Update-Lifecycle $same @($a, $a, $ad) 1
Update-Lifecycle $same @('[D 2026-01-15 19:39:46] [0] FPS:14.2/0, L:3.5/10.0, B:0.2/5.0, N:0/0/0') 6
if ((Test-Idle $same 15 10) -or -not (Test-Idle $same 16 10)) { throw 'FPS heartbeat deferral test failed.' }

$tmpDir = Join-Path ([IO.Path]::GetTempPath()) ("parsec-auto-hdr-test-" + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($tmpDir)
try {
    $tmpMetrics = Join-Path $tmpDir 'metrics_host.json'
    [IO.File]::WriteAllText($tmpMetrics, '{"remaining_guest_count": 1}')
    if (-not (Test-MetricsRemainingGuests $tmpMetrics ([datetime]::UtcNow.AddSeconds(-1)))) { throw 'Metrics remaining_guest_count=1 test failed.' }
    [IO.File]::WriteAllText($tmpMetrics, '{"remaining_guest_count": 0}')
    if (Test-MetricsRemainingGuests $tmpMetrics ([datetime]::UtcNow.AddSeconds(-1))) { throw 'Metrics remaining_guest_count=0 test failed.' }

    # 4. Reboot-stable StableKey, legacy v1 fallback, and generalized target selection
    $samplePath1 = '\\?\DISPLAY#DEMO0001#1&00000001&0&UID100#{e6f07b5f-ee97-4a90-b076-33f57bf4eaa7}'
    $samplePath2 = '\\?\DISPLAY#DEMO0002#1&00000002&0&UID200#{e6f07b5f-ee97-4a90-b076-33f57bf4eaa7}'
    $t1 = [DisplayHdr+Target]::new()
    $t1.Name = 'Demo HDR Monitor 1'
    $t1.DevicePath = $samplePath1
    $t1.Manufacturer = 0x1234
    $t1.Product = 0x5678
    $t1.Connector = 1
    $t1.Technology = 5
    $t1.SourceAdapter = 99999
    $t1.TargetAdapter = 99999
    $t1.SourceId = 0
    $t1.TargetId = 100
    $t1.Available = $true
    $t1.HdrSupported = $true
    $t1.WindowsUseHdr = $true

    $t2 = [DisplayHdr+Target]::new()
    $t2.Name = 'Demo HDR Monitor 2'
    $t2.DevicePath = $samplePath2
    $t2.Manufacturer = 0x1234
    $t2.Product = 0x5679
    $t2.Connector = 2
    $t2.Technology = 5
    $t2.Available = $true
    $t2.HdrSupported = $true
    $t2.WindowsUseHdr = $false

    $legacyV1 = "$samplePath1|11111:0|11111:100|5|True"
    if (-not [DisplayHdr]::MatchesKey($t1, $t1.StableKey, $null)) { throw 'StableKey match failed.' }
    if (-not [DisplayHdr]::MatchesKey($t1, $null, $legacyV1)) { throw 'Legacy v1 fallback after LUID change failed.' }
    if ([DisplayHdr]::MatchesKey($t2, $t1.StableKey, $null)) { throw 'Second monitor falsely matched StableKey.' }

    $cfgAuto = @{ TargetStableKey = ''; TargetDevicePath = ''; RequireSingleDisplay = $true }
    if ($null -eq (Select-HdrTarget @($t1) $cfgAuto)) { throw 'Single-display auto-select failed.' }
    if ($null -ne (Select-HdrTarget @($t1, $t2) $cfgAuto)) { throw 'Multi-display should be rejected when RequireSingleDisplay=true.' }
    $cfgPinned = @{ TargetStableKey = $t1.StableKey; TargetDevicePath = ''; RequireSingleDisplay = $false }
    $picked = Select-HdrTarget @($t1, $t2) $cfgPinned
    if ($null -eq $picked -or $picked.StableKey -ne $t1.StableKey) { throw 'Pinned multi-display selection failed.' }

    # 5. Multi-MB filtered Open(), >100KB 64KB-chunk pre-filtered Poll(), partial lines, FSW wakeup, and rotation
    $tmpLog = Join-Path $tmpDir 'log.txt'
    $tmpStop = Join-Path $tmpDir 'stop.request'
    $tmpRot = Join-Path $tmpDir 'log.txt.old'
    $sb = [Text.StringBuilder]::new(5 * 1024 * 1024 + 65536)
    $pad = "[D 2026-01-15 19:00:00] [0] FPS:12.0/0, L:3.5/10.0, B:0.2/5.0, N:0/0/0`r`n"
    while ($sb.Length -lt 5 * 1024 * 1024) { $null = $sb.Append($pad) }
    $null = $sb.Append("[F 2026-01-15 19:10:00] ===== Parsec: Started =====`r`n")
    $null = $sb.Append("[D 2026-01-15 19:10:05] hosting: Initial Username '$env:USERNAME'[2].`r`n")
    for ($k = 0; $k -lt 400; $k++) {
        $null = $sb.Append("[D 2026-01-15 19:12:00] [0] FPS:14.0/0, L:3.0/8.0, B:0.1/4.0, N:0/0/0`r`n")
    }
    [IO.File]::WriteAllText($tmpLog, $sb.ToString())
    $opened = [DisplayHdr+LogTailer]::Open($tmpLog)
    if (-not $opened.HasStartMarker -or $opened.Offset -lt 5MB -or $opened.RelevantLines.Count -ne 1) {
        throw "Open() failed to filter historical FPS lines (got $($opened.RelevantLines.Count))."
    }
    if ($opened.Tailer.Poll().Changed) { throw 'Unchanged poll reported change.' }

    $burst = [Text.StringBuilder]::new(140000)
    for ($k = 0; $k -lt 2200; $k++) {
        $null = $burst.Append("[D 2026-01-15 19:13:00] encoder = hw codec = h265 rc = lcvbr`r`n")
    }
    $null = $burst.Append("[I 2026-01-15 19:13:05] Alice#1001 connected.`r`n")
    $null = $burst.Append("[D 2026-01-15 19:13:09] [0] FPS:15.0/0, L:3.2/8.0, B:0.1/4.0, N:0/0/0`r`n")
    [IO.File]::AppendAllText($tmpLog, $burst.ToString())
    $burstState = New-Lifecycle
    $drainBox = @{ Rotated = $false; Restarted = $false; StartTime = $null }
    Invoke-PollDrain $opened.Tailer $burstState 10.0 $false $drainBox
    if ($burstState.Clients.Count -ne 1 -or $burstState.LastActivity -ne 10.0) {
        throw 'Multi-chunk (>100KB) pre-filtered poll drain failed.'
    }

    [IO.File]::AppendAllText($tmpLog, '[I 2026-01-15 19:13:15] Alice#1001 discon')
    if ($opened.Tailer.Poll().Changed) { throw 'Partial line should not emit.' }
    [IO.File]::AppendAllText($tmpLog, "nected.`r`n")
    $pFull = $opened.Tailer.Poll()
    if (-not $pFull.Changed -or $pFull.Lines.Count -ne 1 -or $pFull.Lines[0] -cne '[I 2026-01-15 19:13:15] Alice#1001 disconnected.') {
        throw 'Completed incremental line poll failed.'
    }

    $waiter = [DisplayHdr+LogSignalWaiter]::new($tmpLog, $tmpStop)
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        [IO.File]::AppendAllText($tmpLog, "[D 2026-01-15 19:13:20] codec = h265`r`n")
        if (-not $waiter.Wait(2000) -or $sw.ElapsedMilliseconds -gt 1500) { throw 'FSW failed to wake on log write.' }
        $sw.Restart()
        [IO.File]::WriteAllText($tmpStop, '')
        if (-not $waiter.Wait(2000) -or $sw.ElapsedMilliseconds -gt 1500) { throw 'FSW failed to wake on stop.request.' }
    } finally { $waiter.Dispose() }

    [IO.File]::Move($tmpLog, $tmpRot)
    [IO.File]::WriteAllText($tmpLog, "[I 2026-01-15 19:14:00] Alice#1001 disconnected.`r`n")
    if (-not $opened.Tailer.Poll().Rotated) { throw 'Log rotation detection failed.' }
    $openedRot = [DisplayHdr+LogTailer]::Open($tmpLog)
    if ($openedRot.HasStartMarker -or $openedRot.RelevantLines.Count -ne 1) {
        throw 'Rotated markerless log open failed.'
    }

    # 6. Dynamic wait calculation
    $idleWait = Get-WaitMilliseconds $same 10.0 $false 10.0
    $debounceWait = Get-WaitMilliseconds $same 15.2 $true 10.0
    if ($idleWait -ne 3000 -or $debounceWait -gt 900 -or $debounceWait -lt 700) {
        throw "Dynamic wait timing failed (idle=$idleWait, debounce=$debounceWait)."
    }
} finally {
    if ([IO.Directory]::Exists($tmpDir)) { [IO.Directory]::Delete($tmpDir, $true) }
}

Write-Output 'PASS: all portable Parsec Auto HDR unit and integration tests succeeded.'
