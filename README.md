# Parsec Auto HDR (Windows 11)

Automatically toggles Windows **Settings -> System -> Display -> Use HDR** off when the first Parsec client connects to your Windows 11 host, and safely restores your original HDR setting after the last client disconnects and stays idle.

Built for zero-dependency Windows PowerShell 5.1 + Win32 `DisplayConfig` APIs — no third-party binaries, no blind `Win+Alt+B` keyboard hotkeys, and designed with a crash/reboot-safe recovery journal.

## Why This Instead of Hotkey / Simple Polling Scripts?

| Aspect | Simple Hotkey / Polling Scripts | Parsec Auto HDR |
| --- | --- | --- |
| **HDR Toggle Method** | Simulates `Win+Alt+B` (blind toggle, focus/Game Bar dependent, can invert state) | Official Win32 DisplayConfig (`GET_ADVANCED_COLOR_INFO_2` user-HDR bit + `SET_HDR_STATE`) with readback verification |
| **Crash / Reboot Safety** | Leaves HDR stuck off if Parsec or host crashes | Flush-and-move `restore.json` journal keyed by reboot-stable `StableKey` (no volatile adapter LUIDs) + dedicated `Recover` mode |
| **Log Monitoring** | Re-reads whole `log.txt` in tight loops or breaks on log rotation | `FileSystemWatcher` event wakeup + 3s fallback, incremental byte-offset tailer, C# byte-level pre-filtering, fixed 64 KB buffer (zero LOH), automatic rotation re-attach |
| **Reconnect & Concurrency** | Restores mid-reconnect or prematurely on short disconnects | 10s quiet debounce, pre-write recheck (prevents skipped HDR-off on fast reconnect), `[n] FPS:` heartbeat + `metrics_host.json` `remaining_guest_count` guard |
| **Auto-Start Reliability** | Crashes at logon if Parsec starts later | Interactive Task Scheduler (`AtLogOn` + `IgnoreNew`) with 90s Parsec startup grace wait |

## Requirements

- **Windows 11 (24H2 or newer recommended)** supporting `DISPLAYCONFIG_DEVICE_INFO_GET_ADVANCED_COLOR_INFO_2` (15) and `DISPLAYCONFIG_DEVICE_INFO_SET_HDR_STATE` (16).
- **Windows PowerShell 5.1** (built into Windows; no external runtime or module installs required).
- **Parsec Host** installed on Windows (supports both per-user `%APPDATA%\Parsec\log.txt` and per-machine `%ProgramData%\Parsec\log.txt`).
- Must run inside the **active interactive desktop console session** (DisplayConfig HDR APIs require an interactive session; Task Scheduler `Interactive` logon type handles this cleanly).

## Repository Layout

```text
parsec-auto-hdr/
├── src/
│   ├── DisplayHdr.cs          # Win32 DisplayConfig P/Invoke, SafeHandle process monitor, FSW signaler, incremental LogTailer
│   ├── ParsecAutoHdr.ps1      # Main daemon (-Mode Live | DryRun | Recover)
│   └── Probe.ps1              # Read-only display capability & StableKey inspector
├── scripts/
│   ├── Install.ps1            # Installs to %LOCALAPPDATA%\ParsecAutoHdr and registers Scheduled Tasks
│   └── Uninstall.ps1          # Gracefully stops watcher, unregisters tasks, optionally purges files
├── tests/
│   └── SelfTest.ps1           # Self-contained unit & integration tests (no live display mutation)
├── config.example.json        # Optional display pinning and timing configuration
├── LICENSE                    # MIT License
└── README.md
```

## Quick Start

### 1. Inspect Your Displays (Read-Only)

Run from a normal PowerShell prompt inside your Windows desktop session:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\src\Probe.ps1
```

This prints your active displays, including each display's `StableKey`, `DevicePath`, `HdrSupported`, and current `WindowsUseHdr` state.

### 2. Install

Basic manual-start installation (zero auto-start triggers; auto-selects your sole active HDR display):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Install.ps1
```

Pin your current single HDR display into `config.json`, enable interactive logon auto-start, and start immediately:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Install.ps1 -PinCurrentDisplay -EnableAutoStart -StartNow
```

Multi-monitor setups: copy `config.example.json` to `%LOCALAPPDATA%\ParsecAutoHdr\config.json`, set `targetStableKey` from `Probe.ps1`, and set `"requireSingleDisplay": false`.

### 3. Manual Control & Testing

| Task Name | Purpose |
| --- | --- |
| `ParsecAutoHdr-Live` | Continuous watcher (switches HDR off on first connect, restores 10s after last disconnect, rearms for next session). |
| `ParsecAutoHdr-DryRun` | Observes one complete connect/disconnect cycle without modifying HDR. |
| `ParsecAutoHdr-Recover` | Safely restores original HDR from `restore.json` (even after Parsec exit, log rotation/missing, or system reboot). |
| `ParsecAutoHdr-Probe` | Writes a read-only display snapshot to `probe.json`. |

Start manually:

```powershell
schtasks /Run /TN ParsecAutoHdr-Live
```

Stop gracefully (finishes any active stream and restores HDR before exiting):

```powershell
New-Item "$env:LOCALAPPDATA\ParsecAutoHdr\stop.request" -ItemType File -Force
```

Run portable self-tests (safe anywhere, does not modify display settings or require Parsec to be running):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\SelfTest.ps1
```

## Crash & Reboot Recovery Design

1. **Journal Before Write**: Before turning HDR off, `Live` writes `restore.json.new`, flushes to disk (`Flush($true)`), and atomically moves it to `restore.json`. The journal stores `StableKey` (`DevicePath|Manufacturer:Product|Connector|Technology`) rather than boot-volatile Windows adapter LUIDs.
2. **Verified Cleanup**: `restore.json` is deleted only after `DISPLAYCONFIG_SET_HDR_STATE` succeeds and DisplayConfig readback confirms `WindowsUseHdr == Original`.
3. **Resilient `Recover` Mode**:
   - If `Parsec` exited or is not running: waits a 10s quiet window, restores HDR via `StableKey`, and deletes `restore.json`.
   - If `log.txt` rotated, lost its start marker, or is missing while `parsecd.exe` is running: enters a 15s stream-silence fallback (watching for connect events and `[n] FPS:` heartbeats) before restoring.
   - If the host rebooted or the GPU driver reset (changing adapter LUIDs): `StableKey` resolves the current live `TargetAdapter`/`TargetId` and restores cleanly, unblocking `Live`.
4. **Live Startup Guard**: `Live` refuses to start while an unresolved `restore.json` exists, preventing silent loss of the user's original HDR state.

## Uninstall

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Uninstall.ps1
```

To also delete installed files after confirming HDR is restored (will refuse if `restore.json` is still pending unless `-Force` is passed):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Uninstall.ps1 -PurgeFiles
```

## Known Boundaries

- **Same-Account Concurrent Clients**: Parsec's host `log.txt` logs `<Username>#<UserId> connected.` / `disconnected.` without a per-connection session ID. This tool mitigates premature restore under same-account concurrency using `[n] FPS:` heartbeat deferral and `metrics_host.json` (`remaining_guest_count`), but if a second same-account connection produces zero log/metrics activity for >10s after the first disconnects, log-based detection cannot distinguish them.
- **Display-Restore Reconnect Race**: Display enumeration and `DisplayConfigSetDeviceInfo` are separate OS APIs without cross-process atomicity. The restore path pre-stages display resolution before performing a final microsecond-scale incremental log poll right before writing, minimizing (though not mathematically eliminating) the race window.
- **Single Console User**: Designed for interactive desktop sessions (`SessionId == WTSGetActiveConsoleSessionId()`). Headless/Session-0 services cannot call user-session DisplayConfig HDR setters.
- **Transient Capture Reset**: Toggling Windows HDR causes Parsec's DXGI desktop duplication to briefly re-initialize (`DXGI_ERROR_ACCESS_LOST`); the stream automatically recovers without disconnecting.

## License

MIT License. See [LICENSE](LICENSE).
