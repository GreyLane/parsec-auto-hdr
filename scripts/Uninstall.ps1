param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'ParsecAutoHdr'),
    [string]$TaskPrefix = 'ParsecAutoHdr',
    [switch]$PurgeFiles,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$journal = Join-Path $InstallDir 'restore.json'
$stopFile = Join-Path $InstallDir 'stop.request'

$liveTask = Get-ScheduledTask -TaskName "$TaskPrefix-Live" -ErrorAction SilentlyContinue
if ($null -ne $liveTask -and $liveTask.State -eq 'Running') {
    if (Test-Path -LiteralPath $InstallDir) {
        New-Item -Path $stopFile -ItemType File -Force | Out-Null
        Write-Host 'Requested graceful stop via stop.request; waiting up to 20s...'
        for ($i = 0; $i -lt 20; $i++) {
            Start-Sleep -Seconds 1
            if ((Get-ScheduledTask -TaskName "$TaskPrefix-Live").State -ne 'Running') { break }
        }
    }
    if ((Get-ScheduledTask -TaskName "$TaskPrefix-Live").State -eq 'Running') {
        if (-not $Force) {
            throw 'ParsecAutoHdr-Live is still running (possibly waiting for an active stream or HDR restore). Re-run after disconnect or pass -Force.'
        }
        Stop-ScheduledTask -TaskName "$TaskPrefix-Live" -ErrorAction SilentlyContinue
    }
}

if ([IO.File]::Exists($journal) -and -not $Force) {
    throw "Pending restore record found at $journal. Run $TaskPrefix-Recover first to restore original HDR, or pass -Force to uninstall anyway."
}

foreach ($suffix in @('Live', 'DryRun', 'Recover', 'Probe')) {
    $name = "$TaskPrefix-$suffix"
    if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
        Write-Host "Removed scheduled task: $name"
    }
}

if ($PurgeFiles -and (Test-Path -LiteralPath $InstallDir)) {
    Remove-Item -LiteralPath $InstallDir -Recurse -Force
    Write-Host "Removed directory: $InstallDir"
}
