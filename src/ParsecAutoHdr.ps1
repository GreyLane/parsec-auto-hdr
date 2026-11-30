param(
    [ValidateSet('DryRun','Live','Recover')]
    [string]$Mode = 'DryRun',
    [string]$ConfigPath = '',
    [string]$TargetStableKey = '',
    [string]$TargetDevicePath = '',
    [string]$LogPath = '',
    [string]$ProcessName = 'parsecd',
    [int]$RestoreDelaySeconds = 0,
    [int]$DegradedRestoreDelaySeconds = 0,
    [int]$StartupGraceSeconds = 0
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$journal = Join-Path $root 'restore.json'
$stop = Join-Path $root 'stop.request'
$hostProcName = $ProcessName
$expectedUser = $env:USERNAME
$idleFallbackWaitMs = 3000
$debounceMaxWaitMs = 1500
$processProbeIntervalSeconds = 2.0
$idleTopologyCheckSeconds = 5.0
$ownerRegex = '^\[D \d{4}-\d\d-\d\d \d\d:\d\d:\d\d\] hosting: Initial Username ''(?<user>[^'']+)''\[(?<session>\d+)\]\.$'
$eventRegex = '^\[I \d{4}-\d\d-\d\d \d\d:\d\d:\d\d\] .+#(?<id>\d+) (?<action>connected|disconnected)\.$'
$streamActivityRegex = '^\[[DI] \d{4}-\d\d-\d\d \d\d:\d\d:\d\d\] (?:\[\d+\] FPS:|dxgi\s+=|net\s+= BUD\|)'

function Load-AutoHdrConfig([string]$Path, [string]$CliStableKey, [string]$CliDevicePath, [string]$CliLogPath, [int]$CliDelay, [int]$CliDegradedDelay, [int]$CliGrace) {
    $cfg = @{
        TargetStableKey = ''
        TargetDevicePath = ''
        RequireSingleDisplay = $true
        RestoreDelaySeconds = 10
        DegradedRestoreDelaySeconds = 15
        StartupGraceSeconds = 90
        LogPath = ''
    }
    $resolvedCfgPath = if ([string]::IsNullOrWhiteSpace($Path)) { Join-Path $root 'config.json' } else { $Path }
    if ([IO.File]::Exists($resolvedCfgPath)) {
        $raw = [IO.File]::ReadAllText($resolvedCfgPath) | ConvertFrom-Json
        if ($null -ne $raw.PSObject.Properties['targetStableKey'] -and $null -ne $raw.targetStableKey) { $cfg.TargetStableKey = [string]$raw.targetStableKey }
        if ($null -ne $raw.PSObject.Properties['targetDevicePath'] -and $null -ne $raw.targetDevicePath) { $cfg.TargetDevicePath = [string]$raw.targetDevicePath }
        if ($null -ne $raw.PSObject.Properties['requireSingleDisplay'] -and $raw.requireSingleDisplay -is [bool]) { $cfg.RequireSingleDisplay = [bool]$raw.requireSingleDisplay }
        if ($null -ne $raw.PSObject.Properties['restoreDelaySeconds'] -and [int]$raw.restoreDelaySeconds -gt 0) { $cfg.RestoreDelaySeconds = [int]$raw.restoreDelaySeconds }
        if ($null -ne $raw.PSObject.Properties['degradedRestoreDelaySeconds'] -and [int]$raw.degradedRestoreDelaySeconds -gt 0) { $cfg.DegradedRestoreDelaySeconds = [int]$raw.degradedRestoreDelaySeconds }
        if ($null -ne $raw.PSObject.Properties['startupGraceSeconds'] -and [int]$raw.startupGraceSeconds -ge 0) { $cfg.StartupGraceSeconds = [int]$raw.startupGraceSeconds }
        if ($null -ne $raw.PSObject.Properties['logPath'] -and $null -ne $raw.logPath) { $cfg.LogPath = [string]$raw.logPath }
    }
    if (-not [string]::IsNullOrWhiteSpace($CliStableKey)) { $cfg.TargetStableKey = $CliStableKey }
    if (-not [string]::IsNullOrWhiteSpace($CliDevicePath)) { $cfg.TargetDevicePath = $CliDevicePath }
    if (-not [string]::IsNullOrWhiteSpace($CliLogPath)) { $cfg.LogPath = $CliLogPath }
    if ($CliDelay -gt 0) { $cfg.RestoreDelaySeconds = $CliDelay }
    if ($CliDegradedDelay -gt 0) { $cfg.DegradedRestoreDelaySeconds = $CliDegradedDelay }
    if ($CliGrace -gt 0) { $cfg.StartupGraceSeconds = $CliGrace }
    $cfg
}

function Resolve-ParsecLogPath([string]$ExplicitPath) {
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) { return $ExplicitPath }
    $candidates = @(
        (Join-Path $env:APPDATA 'Parsec\log.txt'),
        (Join-Path $env:ProgramData 'Parsec\log.txt')
    )
    $best = $null
    $bestTime = [datetime]::MinValue
    foreach ($p in $candidates) {
        if ([IO.File]::Exists($p)) {
            $t = [IO.File]::GetLastWriteTimeUtc($p)
            if ($null -eq $best -or $t -gt $bestTime) {
                $best = $p
                $bestTime = $t
            }
        }
    }
    if ($null -ne $best) { return $best }
    return $candidates[0]
}

function Write-AutoHdrLog([string]$Message) {
    $line = '{0:o} [{1}] {2}' -f (Get-Date), $Mode, $Message
    Add-Content -LiteralPath (Join-Path $root 'parsec-auto-hdr.log') -Value $line
    Write-Host $line
}

function New-Lifecycle {
    @{
        Clients = [Collections.Generic.HashSet[string]]::new()
        IdleSince = $null
        HostReady = $false
        LastDisconnectUtc = $null
        LastActivity = $null
    }
}

function Update-Lifecycle($State, [string[]]$Lines, [double]$Now) {
    if ($null -eq $Lines -or $Lines.Count -eq 0) { return }
    foreach ($line in $Lines) {
        if ([string]::IsNullOrEmpty($line)) { continue }
        if ($line.EndsWith('connected.', [StringComparison]::Ordinal) -or
            $line.EndsWith('disconnected.', [StringComparison]::Ordinal)) {
            if ($line -cmatch $eventRegex) {
                $id = $Matches.id
                if ($Matches.action -ceq 'connected') {
                    $State.LastActivity = $Now
                    if ($State.Clients.Add($id)) { $State.IdleSince = $null }
                } else {
                    $null = $State.Clients.Remove($id)
                    if ($State.Clients.Count -eq 0) {
                        $State.IdleSince = $Now
                        $State.LastDisconnectUtc = [datetime]::UtcNow
                    }
                }
                continue
            }
        }
        if (($line.IndexOf('] FPS:', [StringComparison]::Ordinal) -ge 0 -or
             $line.IndexOf('dxgi', [StringComparison]::Ordinal) -ge 0 -or
             $line.IndexOf('= BUD|', [StringComparison]::Ordinal) -ge 0) -and
            $line -cmatch $streamActivityRegex) {
            $State.LastActivity = $Now
            # Defer restore if stream activity continues while client set appears empty (e.g., same-account concurrency).
            if ($State.Clients.Count -eq 0 -and $null -ne $State.IdleSince) {
                $State.IdleSince = $Now
            }
        }
    }
}

function Update-OwnerAndLifecycle($State, [string[]]$Lines, [double]$Now, [bool]$RequireOwnerBeforeEvent) {
    if ($null -eq $Lines -or $Lines.Count -eq 0) { return }
    foreach ($line in $Lines) {
        if ([string]::IsNullOrEmpty($line)) { continue }
        if ($line.IndexOf('hosting: Initial Username ', [StringComparison]::Ordinal) -ge 0 -and $line -cmatch $ownerRegex) {
            if ($Matches.user -ine $expectedUser -or [int]$Matches.session -ne $script:session) {
                throw 'Parsec host announced a different user or console session.'
            }
            $State.HostReady = $true
            continue
        }
        if ($line.EndsWith('connected.', [StringComparison]::Ordinal) -or
            $line.EndsWith('disconnected.', [StringComparison]::Ordinal)) {
            if ($line -cmatch $eventRegex) {
                if ($RequireOwnerBeforeEvent -and -not $State.HostReady) {
                    throw 'Client event appeared before the host announced its console session.'
                }
                $id = $Matches.id
                if ($Matches.action -ceq 'connected') {
                    $State.LastActivity = $Now
                    if ($State.Clients.Add($id)) { $State.IdleSince = $null }
                } else {
                    $null = $State.Clients.Remove($id)
                    if ($State.Clients.Count -eq 0) {
                        $State.IdleSince = $Now
                        $State.LastDisconnectUtc = [datetime]::UtcNow
                    }
                }
                continue
            }
        }
        if (($line.IndexOf('] FPS:', [StringComparison]::Ordinal) -ge 0 -or
             $line.IndexOf('dxgi', [StringComparison]::Ordinal) -ge 0 -or
             $line.IndexOf('= BUD|', [StringComparison]::Ordinal) -ge 0) -and
            $line -cmatch $streamActivityRegex) {
            $State.LastActivity = $Now
            if ($State.Clients.Count -eq 0 -and $null -ne $State.IdleSince) {
                $State.IdleSince = $Now
            }
        }
    }
}

function Test-Idle($State, [double]$Now, [double]$QuietSeconds) {
    $State.Clients.Count -eq 0 -and $null -ne $State.IdleSince -and ($Now - $State.IdleSince) -ge $QuietSeconds
}

function Get-IdleAction($State, [double]$Now, [bool]$CyclePending, [bool]$Stopping, [string]$RunMode, [double]$QuietSeconds) {
    if (-not (Test-Idle $State $Now $QuietSeconds)) { return 'Wait' }
    if ($Stopping -or $RunMode -eq 'Recover') { return 'Finish' }
    if (-not $CyclePending) { return 'Wait' }
    if ($RunMode -eq 'Live') { return 'Rearm' }
    'Finish'
}

function Get-WaitMilliseconds($State, [double]$Now, [bool]$NeedsQuietTimer, [double]$QuietSeconds) {
    if (-not $NeedsQuietTimer -or $State.Clients.Count -gt 0 -or $null -eq $State.IdleSince) {
        return $idleFallbackWaitMs
    }
    $remaining = ($QuietSeconds - ($Now - $State.IdleSince)) * 1000.0
    if ($remaining -le 50.0) { return 50 }
    if ($remaining -ge $debounceMaxWaitMs) { return $debounceMaxWaitMs }
    return [int][Math]::Ceiling($remaining)
}

function Test-MetricsRemainingGuests([string]$Path, $SinceUtc) {
    if ($null -eq $SinceUtc -or -not [IO.File]::Exists($Path)) { return $false }
    try {
        $info = [IO.FileInfo]::new($Path)
        if ($info.LastWriteTimeUtc -lt $SinceUtc.AddSeconds(-2)) {
            return $false
        }
        $raw = [IO.File]::ReadAllText($Path)
        if ($raw -match '"remaining_guest_count"\s*:\s*(\d+)') {
            return ([int]$Matches[1] -gt 0)
        }
    } catch {
        # Advisory signal only; never block recovery on metrics read errors.
    }
    $false
}

function Get-StableTopology($Targets) {
    if ($null -eq $Targets -or $Targets.Count -eq 0) { return '' }
    $keys = [Collections.Generic.List[string]]::new($Targets.Count)
    foreach ($t in $Targets) {
        $keys.Add("$($t.StableKey)|$($t.Available)")
    }
    $keys.Sort([StringComparer]::Ordinal)
    [string]::Join("`n", $keys)
}

function Test-HdrCapableTarget($Target) {
    $null -ne $Target -and
    $Target.Available -and
    $Target.ColorError -eq 0 -and
    $Target.HdrSupported -and
    -not $Target.LimitedByPolicy
}

function Select-HdrTarget($Targets, $Config) {
    if ($null -eq $Targets -or $Targets.Count -eq 0) { return $null }
    if ($Config.RequireSingleDisplay -and $Targets.Count -ne 1) { return $null }

    $matched = $null
    $count = 0
    foreach ($t in $Targets) {
        if (-not (Test-HdrCapableTarget $t)) { continue }
        $ok = $false
        if (-not [string]::IsNullOrWhiteSpace($Config.TargetStableKey)) {
            $ok = [string]::Equals($t.StableKey, $Config.TargetStableKey, [StringComparison]::OrdinalIgnoreCase)
        } elseif (-not [string]::IsNullOrWhiteSpace($Config.TargetDevicePath)) {
            $ok = [string]::Equals($t.DevicePath, $Config.TargetDevicePath, [StringComparison]::OrdinalIgnoreCase)
        } else {
            $ok = $true
        }
        if ($ok) {
            $matched = $t
            $count++
        }
    }
    if ($count -eq 1) { return $matched }
    return $null
}

function Read-RestoreRecord {
    if (-not [IO.File]::Exists($journal)) { return $null }
    $saved = [IO.File]::ReadAllText($journal) | ConvertFrom-Json
    $stableKey = $null
    $legacyKey = $null
    if ($null -ne $saved.PSObject.Properties['StableKey']) { $stableKey = [string]$saved.StableKey }
    if ($null -ne $saved.PSObject.Properties['Key']) { $legacyKey = [string]$saved.Key }
    if ($saved.Original -isnot [bool] -or
        ([string]::IsNullOrWhiteSpace($stableKey) -and [string]::IsNullOrWhiteSpace($legacyKey))) {
        throw 'Invalid restore record.'
    }
    if ($saved.Machine -ne $env:COMPUTERNAME -or $saved.User -ne $env:USERNAME) {
        throw 'Restore record belongs to a different host or user.'
    }
    @{
        StableKey = $stableKey
        LegacyKey = $legacyKey
        Original = [bool]$saved.Original
        Name = [string]$saved.Name
    }
}

function Confirm-Hdr([string]$StableKey, [string]$LegacyKey, [bool]$Enabled) {
    for ($attempt = 0; $attempt -lt 10; $attempt++) {
        $targets = [DisplayHdr]::Read()
        $matched = $null
        $count = 0
        foreach ($t in $targets) {
            if ($t.ColorError -eq 0 -and [DisplayHdr]::MatchesKey($t, $StableKey, $LegacyKey)) {
                $matched = $t
                $count++
            }
        }
        if ($count -eq 1 -and $matched.WindowsUseHdr -eq $Enabled) { return }
        Start-Sleep -Milliseconds 200
    }
    throw 'Windows Use HDR readback did not confirm the requested state.'
}

function Save-Hdr($Target) {
    $temp = "$journal.new"
    $record = [ordered]@{
        Version = 2
        StableKey = $Target.StableKey
        DevicePath = $Target.DevicePath
        Key = $Target.TopologyKey
        Original = [bool]$Target.WindowsUseHdr
        Name = $Target.Name
        Machine = $env:COMPUTERNAME
        User = $env:USERNAME
    } | ConvertTo-Json
    $bytes = [Text.Encoding]::UTF8.GetBytes($record)
    $file = [IO.File]::Open($temp, 'Create', 'Write', 'None')
    try {
        $file.Write($bytes, 0, $bytes.Length)
        $file.Flush($true)
    } finally { $file.Dispose() }
    [IO.File]::Move($temp, $journal)
}

function Invoke-PollDrain($Tailer, $State, [double]$Now, [bool]$IsDryRun, $OutResult) {
    $OutResult.Rotated = $false
    $OutResult.Restarted = $false
    $OutResult.StartTime = $null
    for ($step = 0; $step -lt 32; $step++) {
        $poll = $Tailer.Poll()
        if (-not $poll.Changed) { break }
        if ($poll.Rotated) {
            $OutResult.Rotated = $true
            break
        }
        if ($poll.Restarted) {
            $OutResult.Restarted = $true
            $OutResult.StartTime = $poll.StartTime
            if ($IsDryRun) {
                $State.Clients.Clear()
                $State.IdleSince = $null
                $State.HostReady = $false
                Update-OwnerAndLifecycle $State $poll.Lines $Now $true
            } else {
                Update-Lifecycle $State $poll.Lines $Now
            }
        } else {
            if ($IsDryRun) {
                Update-OwnerAndLifecycle $State $poll.Lines $Now $true
            } else {
                Update-Lifecycle $State $poll.Lines $Now
            }
        }
        if (-not $poll.HasMore) { break }
    }
}

function Invoke-SafeRestore($Tailer, $State, $Clock, [double]$QuietSeconds, [bool]$AllowWithoutLog, [bool]$HostRunning, $DrainBox, [string]$MetricsFile) {
    $saved = Read-RestoreRecord
    if ($null -eq $saved) { return $true }

    # Pre-stage display resolution before the final log check to minimize the reconnect race window.
    $resolved = [DisplayHdr]::ResolveTarget($saved.StableKey, $saved.LegacyKey, $false)

    if ($HostRunning -and (Test-MetricsRemainingGuests $MetricsFile $State.LastDisconnectUtc)) {
        $State.IdleSince = $Clock.Elapsed.TotalSeconds
        Write-AutoHdrLog 'Parsec metrics indicate remaining guests; deferring Windows Use HDR restore.'
        return $false
    }

    if ($null -ne $Tailer) {
        $drainOk = $true
        try { Invoke-PollDrain $Tailer $State ($Clock.Elapsed.TotalSeconds) $false $DrainBox } catch {
            $drainOk = $false
            if (-not $AllowWithoutLog) { throw }
        }
        if ($drainOk -and ($DrainBox.Rotated -or $DrainBox.Restarted)) {
            if (-not $AllowWithoutLog) {
                $State.IdleSince = $Clock.Elapsed.TotalSeconds
                return $false
            }
        }
        if (-not (Test-Idle $State ($Clock.Elapsed.TotalSeconds) $QuietSeconds)) {
            return $false
        }
    }

    if ($resolved.WindowsUseHdr -ne $saved.Original) {
        [DisplayHdr]::ApplyHdrState($resolved.TargetAdapter, $resolved.TargetId, $saved.Original)
    }
    Confirm-Hdr $saved.StableKey $saved.LegacyKey $saved.Original
    [IO.File]::Delete($journal)
    Write-AutoHdrLog 'Original Windows Use HDR setting restored and verified.'
    $true
}

function Invoke-ConnectDecision($State, [bool]$WasIdle, [ref]$Cycled, [bool]$Quiescing, [bool]$HasTarget, [bool]$OriginalHdr, [scriptblock]$PreWriteCheck, [scriptblock]$WriteOff) {
    $idle = $State.Clients.Count -eq 0
    if (-not ($WasIdle -and -not $idle -and -not $Cycled.Value -and -not $Quiescing)) { return 'None' }
    if (-not $HasTarget) { return 'SkippedTopology' }
    if (-not $OriginalHdr) {
        $Cycled.Value = $true
        return 'AlreadyOff'
    }
    & $PreWriteCheck
    if ($State.Clients.Count -eq 0) {
        # Leave $Cycled unchanged ($false) so a reconnect within the quiet window still turns HDR off.
        return 'DisconnectedBeforeWrite'
    }
    & $WriteOff
    $Cycled.Value = $true
    return 'SwitchedOff'
}

# Allow dot-sourcing for unit tests without running the daemon loop.
if ($MyInvocation.InvocationName -eq '.') { return }

$config = Load-AutoHdrConfig $ConfigPath $TargetStableKey $TargetDevicePath $LogPath $RestoreDelaySeconds $DegradedRestoreDelaySeconds $StartupGraceSeconds
$delay = $config.RestoreDelaySeconds
$degradedDelay = $config.DegradedRestoreDelaySeconds
$startupGraceSeconds = $config.StartupGraceSeconds
$log = Resolve-ParsecLogPath $config.LogPath
$metricsPath = Join-Path (Split-Path $log -Parent) 'metrics_host.json'

$lock = $null
$hostProc = $null
$waiter = $null
try {
    $lock = [IO.File]::Open((Join-Path $root 'run.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    Add-Type -Path (Join-Path $root 'DisplayHdr.cs')
    $script:session = [uint32][Diagnostics.Process]::GetCurrentProcess().SessionId
    if ($script:session -eq 0 -or $script:session -ne [DisplayHdr]::WTSGetActiveConsoleSessionId()) {
        throw 'Run inside the active interactive console session.'
    }

    $drainBox = @{ Rotated = $false; Restarted = $false; StartTime = $null }

    # --- Recover Mode ---
    if ($Mode -eq 'Recover') {
        if (-not [IO.File]::Exists($journal)) {
            Write-AutoHdrLog 'No restore record found; nothing to recover.'
            return
        }
        $saved = Read-RestoreRecord
        $null = [DisplayHdr]::ResolveTarget($saved.StableKey, $saved.LegacyKey, $false)
        Remove-Item -LiteralPath $stop -ErrorAction SilentlyContinue

        $clock = [Diagnostics.Stopwatch]::StartNew()
        $state = New-Lifecycle
        $tailer = $null
        $quietSeconds = $delay
        $degradedMode = $false
        $lastProcProbe = 0.0
        $hostProc = [DisplayHdr]::TryFindHostProcess($hostProcName, $script:session)
        $waiter = [DisplayHdr+LogSignalWaiter]::new($log, $stop)

        if ($null -eq $hostProc) {
            Write-AutoHdrLog "Parsec host is not running in session $script:session. Waiting ${delay}s quiet window before restoring Windows Use HDR."
            $state.IdleSince = 0.0
        } else {
            $logReady = $false
            if ([IO.File]::Exists($log)) {
                try {
                    $opened = [DisplayHdr+LogTailer]::Open($log)
                    $tailer = $opened.Tailer
                    if ($opened.HasStartMarker -and $null -ne $opened.StartTime -and
                        [Math]::Abs(($opened.StartTime - $hostProc.CreationTimeLocal).TotalSeconds) -le 15) {
                        Update-OwnerAndLifecycle $state $opened.RelevantLines 0.0 $false
                        if ($state.HostReady) { $logReady = $true }
                    } else {
                        Update-Lifecycle $state $opened.RelevantLines 0.0
                    }
                } catch {
                    $tailer = $null
                }
            }
            if ($logReady) {
                if ($state.Clients.Count -eq 0) { $state.IdleSince = 0.0 }
                Write-AutoHdrLog "Recover attached to Parsec PID $($hostProc.ProcessId) (log offset $($tailer.Offset), active clients: $($state.Clients.Count))."
            } else {
                $degradedMode = $true
                $quietSeconds = $degradedDelay
                if ($state.Clients.Count -eq 0) { $state.IdleSince = 0.0 }
                Write-AutoHdrLog "Recover attached to Parsec PID $($hostProc.ProcessId) in log-degraded fallback mode; waiting ${degradedDelay}s stream-silence window (active clients: $($state.Clients.Count))."
            }
        }

        while ($true) {
            if ($script:session -ne [DisplayHdr]::WTSGetActiveConsoleSessionId()) { throw 'The interactive console changed.' }
            $now = $clock.Elapsed.TotalSeconds

            if ($null -eq $hostProc) {
                if (($now - $lastProcProbe) -ge $processProbeIntervalSeconds) {
                    $lastProcProbe = $now
                    $startedProc = [DisplayHdr]::TryFindHostProcess($hostProcName, $script:session)
                    if ($null -ne $startedProc) {
                        $hostProc = $startedProc
                        $degradedMode = $true
                        $quietSeconds = $degradedDelay
                        $state = New-Lifecycle
                        $state.IdleSince = $now
                        if ([IO.File]::Exists($log)) {
                            try {
                                $opened = [DisplayHdr+LogTailer]::Open($log)
                                $tailer = $opened.Tailer
                                Update-Lifecycle $state $opened.RelevantLines $now
                            } catch { $tailer = $null }
                        }
                        Write-AutoHdrLog "Parsec host started (PID $($hostProc.ProcessId)) during recovery wait; observing stream silence."
                    }
                }
            } elseif (-not $hostProc.IsAlive()) {
                $hostProc.Dispose()
                $lastProcProbe = $now
                $hostProc = [DisplayHdr]::TryFindHostProcess($hostProcName, $script:session)
                if ($null -eq $hostProc) {
                    $tailer = $null
                    $degradedMode = $false
                    $quietSeconds = $delay
                    $state.Clients.Clear()
                    $state.IdleSince = $now
                    Write-AutoHdrLog "Parsec host exited during recovery; observing ${delay}s quiet window."
                } else {
                    $degradedMode = $true
                    $quietSeconds = $degradedDelay
                    $state.Clients.Clear()
                    $state.IdleSince = $now
                    $tailer = $null
                    Write-AutoHdrLog "Parsec host restarted (PID $($hostProc.ProcessId)) during recovery; observing ${degradedDelay}s stream silence."
                }
            }

            if ($null -ne $hostProc -and $null -eq $tailer -and [IO.File]::Exists($log)) {
                try {
                    $opened = [DisplayHdr+LogTailer]::Open($log)
                    $tailer = $opened.Tailer
                    Update-Lifecycle $state $opened.RelevantLines $now
                } catch { $tailer = $null }
            }

            if ($null -ne $tailer) {
                try {
                    Invoke-PollDrain $tailer $state $now $false $drainBox
                    if ($drainBox.Rotated) {
                        $degradedMode = $true
                        $quietSeconds = $degradedDelay
                        $opened = [DisplayHdr+LogTailer]::Open($log)
                        $tailer = $opened.Tailer
                        Update-Lifecycle $state $opened.RelevantLines $now
                        if ($state.Clients.Count -eq 0) { $state.IdleSince = $now }
                        Write-AutoHdrLog 'Host log rotated during recovery; re-attached in stream-silence mode.'
                    } elseif ($drainBox.Restarted) {
                        $state.Clients.Clear()
                        $state.IdleSince = $now
                    }
                } catch {
                    $tailer = $null
                    $degradedMode = $true
                    $quietSeconds = $degradedDelay
                }
            }

            if (Test-Idle $state $now $quietSeconds) {
                $hostRunning = ($null -ne $hostProc)
                $allowWithoutLog = (-not $hostRunning) -or $degradedMode
                if (Invoke-SafeRestore $tailer $state $clock $quietSeconds $allowWithoutLog $hostRunning $drainBox $metricsPath) {
                    Write-AutoHdrLog 'Finished.'
                    break
                }
            }
            $waitMs = Get-WaitMilliseconds $state ($clock.Elapsed.TotalSeconds) $true $quietSeconds
            $null = $waiter.Wait($waitMs)
        }
        return
    }

    # --- DryRun & Live Modes ---
    if ($Mode -eq 'Live' -and [IO.File]::Exists($journal)) {
        throw 'A previous session left an unresolved restore.json. Run Recover when idle first.'
    }
    Remove-Item -LiteralPath $stop -ErrorAction SilentlyContinue

    $bootClock = [Diagnostics.Stopwatch]::StartNew()
    $bootWaitLogged = $false
    $opened = $null
    $state = $null
    while ($true) {
        if ([IO.File]::Exists($stop)) {
            Write-AutoHdrLog 'Stopped during startup wait.'
            return
        }
        if ($script:session -ne [DisplayHdr]::WTSGetActiveConsoleSessionId()) {
            throw 'The interactive console changed.'
        }
        $log = Resolve-ParsecLogPath $config.LogPath
        $metricsPath = Join-Path (Split-Path $log -Parent) 'metrics_host.json'
        $readyError = $null
        try {
            if (-not [IO.File]::Exists($log)) { throw 'Parsec host log not found.' }
            $opened = [DisplayHdr+LogTailer]::Open($log)
            if (-not $opened.HasStartMarker) { throw 'No Parsec start marker in host log.' }
            $state = New-Lifecycle
            Update-OwnerAndLifecycle $state $opened.RelevantLines 0.0 $true
            if (-not $state.HostReady) { throw 'The latest Parsec start has no matching console-session announcement.' }
            if ($Mode -eq 'Live') {
                if ($null -ne $hostProc) { $hostProc.Dispose(); $hostProc = $null }
                $hostProc = [DisplayHdr]::TryFindHostProcess($hostProcName, $script:session)
                if ($null -eq $hostProc) { throw 'Parsec host process identity unavailable in the console session.' }
                if ([Math]::Abs(($opened.StartTime - $hostProc.CreationTimeLocal).TotalSeconds) -gt 15) {
                    throw 'The latest host log start marker does not match the current Parsec process.'
                }
            }
        } catch {
            $readyError = $_.Exception.Message
        }
        if ($null -eq $readyError) { break }
        if ($Mode -ne 'Live' -or $bootClock.Elapsed.TotalSeconds -ge $startupGraceSeconds) {
            throw $readyError
        }
        if (-not $bootWaitLogged) {
            Write-AutoHdrLog "Waiting for Parsec host initialization ($readyError)."
            $bootWaitLogged = $true
        }
        Start-Sleep -Seconds 3
    }

    if ($state.Clients.Count -ne 0) { throw 'A Parsec client is already active. Start again after it disconnects.' }
    $state.IdleSince = 0.0
    $tailer = $opened.Tailer

    $targets = [DisplayHdr]::Read()
    $initialTarget = Select-HdrTarget $targets $config
    if ($null -eq $initialTarget) {
        throw 'No unique HDR-capable Windows display target matched configuration. Run Probe.ps1 and configure targetStableKey in config.json if using multiple displays.'
    }
    $expectedStableKey = $initialTarget.StableKey
    $expectedTopology = Get-StableTopology $targets

    $waiter = [DisplayHdr+LogSignalWaiter]::new($log, $stop)
    Write-AutoHdrLog "Monitoring host log $($log) (file ID $($opened.Identity), start $($opened.StartTime.ToString('s')), watermark $($opened.Offset) bytes)."
    Write-AutoHdrLog "Session $script:session, initially idle, locked target '$($initialTarget.Name)'. Waiting for $(if ($Mode -eq 'Live') {'client connections until manually stopped'} else {'one test stream'})."

    $clock = [Diagnostics.Stopwatch]::StartNew()
    $cycled = $false
    $quiescing = $false
    $topologyMismatchLogged = $false
    $lastTopologyCheck = 0.0
    $lastProcProbe = 0.0
    $logErrorSince = $null
    $hostExitedSince = $null

    while ($true) {
        if ($script:session -ne [DisplayHdr]::WTSGetActiveConsoleSessionId()) { throw 'The interactive console changed.' }
        $now = $clock.Elapsed.TotalSeconds

        if ($Mode -eq 'Live') {
            if ($null -ne $hostProc -and -not $hostProc.IsAlive()) {
                $hostProc.Dispose()
                $hostProc = $null
                $hostExitedSince = $now
                $lastProcProbe = $now
                if ([IO.File]::Exists($journal)) {
                    Write-AutoHdrLog "Parsec host process exited while Windows Use HDR is off; waiting ${delay}s quiet window to restore."
                    $state.Clients.Clear()
                    $state.IdleSince = $now
                    $quiescing = $true
                } else {
                    throw 'The original Parsec host process exited from the console.'
                }
            } elseif ($null -eq $hostProc) {
                if (($now - $lastProcProbe) -ge $processProbeIntervalSeconds) {
                    $lastProcProbe = $now
                    $replacement = [DisplayHdr]::TryFindHostProcess($hostProcName, $script:session)
                    if ($null -ne $replacement) {
                        $replacement.Dispose()
                        throw 'Parsec host restarted while restore record is pending. Run Recover when idle.'
                    }
                }
                if (($now - $hostExitedSince) -ge $delay) {
                    if (Invoke-SafeRestore $null $state $clock $delay $true $false $drainBox $metricsPath) {
                        Write-AutoHdrLog 'Finished after Parsec host exit.'
                        break
                    }
                }
                $waitMs = Get-WaitMilliseconds $state ($clock.Elapsed.TotalSeconds) $true $delay
                $null = $waiter.Wait($waitMs)
                continue
            }
        }

        $wasIdle = $state.Clients.Count -eq 0
        try {
            Invoke-PollDrain $tailer $state $now ($Mode -eq 'DryRun') $drainBox
            $logErrorSince = $null
            if ($drainBox.Rotated) {
                $reopened = [DisplayHdr+LogTailer]::Open($log)
                $tailer = $reopened.Tailer
                if ($Mode -eq 'DryRun') {
                    Update-OwnerAndLifecycle $state $reopened.RelevantLines $now $false
                } else {
                    Update-Lifecycle $state $reopened.RelevantLines $now
                }
                Write-AutoHdrLog "Host log rotated; continuing incremental tracking on file ID $($reopened.Identity) (offset $($reopened.Offset) bytes)."
            } elseif ($drainBox.Restarted) {
                if ($Mode -eq 'DryRun') {
                    Write-AutoHdrLog "Parsec restarted at $($drainBox.StartTime.ToString('s')); previous stream interrupted if active. New watermark $($tailer.Offset) bytes."
                    $wasIdle = $true
                    $cycled = $false
                    if ($state.HostReady -and $state.Clients.Count -eq 0 -and $null -eq $state.IdleSince) {
                        $state.IdleSince = $now
                    }
                } else {
                    throw 'Parsec host restarted.'
                }
            }
        } catch [IO.IOException] {
            if ($null -eq $logErrorSince) { $logErrorSince = $now }
            if (($now - $logErrorSince) -ge 5.0) { throw "Host log remained inaccessible: $_" }
            $null = $waiter.Wait(500)
            continue
        }

        $idle = $state.Clients.Count -eq 0

        if ($idle -and ($now - $lastTopologyCheck) -ge $idleTopologyCheckSeconds) {
            $lastTopologyCheck = $now
            $targets = [DisplayHdr]::Read()
            if ((Get-StableTopology $targets) -cne $expectedTopology) {
                if (-not $topologyMismatchLogged) {
                    Write-AutoHdrLog 'Display paths changed; Windows Use HDR switching paused while display topology differs.'
                    $topologyMismatchLogged = $true
                }
            } elseif ($topologyMismatchLogged) {
                Write-AutoHdrLog 'Expected Windows display path restored; resuming monitoring.'
                $topologyMismatchLogged = $false
            }
        }

        if ([IO.File]::Exists($stop) -or ($Mode -eq 'DryRun' -and $now -ge 1800)) { $quiescing = $true }

        if ($wasIdle -and -not $idle -and -not $cycled -and -not $quiescing) {
            $targets = [DisplayHdr]::Read()
            $lastTopologyCheck = $now
            $selected = Select-HdrTarget $targets $config
            $hasValidTarget = ($null -ne $selected -and
                               [string]::Equals($selected.StableKey, $expectedStableKey, [StringComparison]::OrdinalIgnoreCase))
            if (-not $hasValidTarget) {
                if (-not $topologyMismatchLogged) {
                    Write-AutoHdrLog 'Display paths do not match expected HDR target; skipping Windows Use HDR switch.'
                    $topologyMismatchLogged = $true
                }
            } else {
                $target = $selected
                Write-AutoHdrLog "First client connected (active: $($state.Clients.Count)). Original Windows Use HDR=$($target.WindowsUseHdr)."
                $tailerHolder = @{ Current = $tailer }
                $decision = Invoke-ConnectDecision $state $wasIdle ([ref]$cycled) $quiescing $true ([bool]$target.WindowsUseHdr) {
                    if ($Mode -eq 'Live') {
                        Invoke-PollDrain $tailerHolder.Current $state ($clock.Elapsed.TotalSeconds) $false $drainBox
                        if ($drainBox.Restarted) { throw 'Parsec host restarted.' }
                        if ($drainBox.Rotated) {
                            $reopened = [DisplayHdr+LogTailer]::Open($log)
                            $tailerHolder.Current = $reopened.Tailer
                            Update-Lifecycle $state $reopened.RelevantLines ($clock.Elapsed.TotalSeconds)
                        }
                    }
                } {
                    if ($Mode -eq 'Live') {
                        if (-not $hostProc.IsAlive()) { throw 'The original Parsec host process exited before switching.' }
                        Save-Hdr $target
                        [DisplayHdr]::ApplyHdrState($target.TargetAdapter, $target.TargetId, $false)
                        Confirm-Hdr $target.StableKey $null $false
                        Write-AutoHdrLog 'Windows Use HDR off verified.'
                    } else {
                        Write-AutoHdrLog 'Would turn off Windows Use HDR.'
                    }
                }
                $tailer = $tailerHolder.Current
                if ($decision -eq 'DisconnectedBeforeWrite') {
                    Write-AutoHdrLog 'Client disconnected before Windows Use HDR could be changed.'
                } elseif ($decision -eq 'AlreadyOff') {
                    Write-AutoHdrLog 'Windows Use HDR already off.'
                }
            }
        }

        if (-not $wasIdle -and $state.Clients.Count -eq 0) {
            Write-AutoHdrLog "Last tracked client disconnected. Waiting ${delay} seconds."
        }

        if ((Get-IdleAction $state $now $cycled $quiescing $Mode $delay) -ne 'Wait') {
            Invoke-PollDrain $tailer $state ($clock.Elapsed.TotalSeconds) ($Mode -eq 'DryRun') $drainBox
            if ($drainBox.Restarted -and $Mode -eq 'Live') { throw 'Parsec host restarted.' }
            if ($drainBox.Rotated) {
                $reopened = [DisplayHdr+LogTailer]::Open($log)
                $tailer = $reopened.Tailer
                Update-Lifecycle $state $reopened.RelevantLines ($clock.Elapsed.TotalSeconds)
                Write-AutoHdrLog "Host log rotated before restore; re-attached to file ID $($reopened.Identity)."
            }
            $action = Get-IdleAction $state ($clock.Elapsed.TotalSeconds) $cycled $quiescing $Mode $delay
            if ($action -ne 'Wait') {
                $restored = $true
                if ($Mode -eq 'Live') {
                    if ([IO.File]::Exists($journal)) {
                        if (-not $hostProc.IsAlive()) { throw 'The original Parsec host process exited before restore.' }
                        $restored = Invoke-SafeRestore $tailer $state $clock $delay $false $true $drainBox $metricsPath
                    }
                } elseif ($cycled) {
                    Write-AutoHdrLog 'Would restore the original Windows Use HDR setting if changed.'
                }
                if ($restored) {
                    if ($action -eq 'Finish') {
                        Write-AutoHdrLog 'Finished.'
                        break
                    }
                    $cycled = $false
                    Write-AutoHdrLog 'Cycle complete. Waiting for the next client connection.'
                }
            }
        }

        $waitMs = Get-WaitMilliseconds $state ($clock.Elapsed.TotalSeconds) ($cycled -or $quiescing) $delay
        $null = $waiter.Wait($waitMs)
    }
} catch {
    Write-AutoHdrLog "Stopped: $_"
    if ([IO.File]::Exists($journal)) {
        Write-AutoHdrLog 'Restore record retained. Run ParsecAutoHdr-Recover after the stream is idle and the original display is available.'
    }
    exit 1
} finally {
    if ($null -ne $waiter) { $waiter.Dispose() }
    if ($null -ne $hostProc) { $hostProc.Dispose() }
    if ($null -ne $lock) { $lock.Dispose() }
}
