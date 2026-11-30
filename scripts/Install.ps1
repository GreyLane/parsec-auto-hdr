param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'ParsecAutoHdr'),
    [string]$TaskPrefix = 'ParsecAutoHdr',
    [switch]$PinCurrentDisplay,
    [switch]$AllowMultiDisplay,
    [switch]$EnableAutoStart,
    [switch]$StartNow
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$srcDir = Join-Path $repoRoot 'src'

if (-not (Test-Path -LiteralPath $InstallDir)) {
    New-Item -Path $InstallDir -ItemType Directory -Force | Out-Null
}

Copy-Item -LiteralPath (Join-Path $srcDir 'DisplayHdr.cs') -Destination (Join-Path $InstallDir 'DisplayHdr.cs') -Force
Copy-Item -LiteralPath (Join-Path $srcDir 'ParsecAutoHdr.ps1') -Destination (Join-Path $InstallDir 'ParsecAutoHdr.ps1') -Force
Copy-Item -LiteralPath (Join-Path $srcDir 'Probe.ps1') -Destination (Join-Path $InstallDir 'Probe.ps1') -Force

$configPath = Join-Path $InstallDir 'config.json'
if ($PinCurrentDisplay) {
    Add-Type -Path (Join-Path $InstallDir 'DisplayHdr.cs')
    $targets = @([DisplayHdr]::Read() | Where-Object { $_.Available -and $_.ColorError -eq 0 -and $_.HdrSupported -and -not $_.LimitedByPolicy })
    if ($targets.Count -ne 1) {
        throw "Expected exactly 1 active HDR-capable display to pin, found $($targets.Count). Run Probe.ps1 and configure config.json manually."
    }
    $cfg = [ordered]@{
        targetStableKey = $targets[0].StableKey
        targetDevicePath = $targets[0].DevicePath
        requireSingleDisplay = (-not $AllowMultiDisplay.IsPresent)
        restoreDelaySeconds = 10
        degradedRestoreDelaySeconds = 15
        startupGraceSeconds = 90
        logPath = ''
    } | ConvertTo-Json
    [IO.File]::WriteAllText($configPath, $cfg)
    Write-Host "Pinned HDR display '$($targets[0].Name)' ($($targets[0].StableKey)) into $configPath"
}

$userId = "$env:COMPUTERNAME\$env:USERNAME"
$principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited
$baseSettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
$probeSettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$mainScript = Join-Path $InstallDir 'ParsecAutoHdr.ps1'
$probeScript = Join-Path $InstallDir 'Probe.ps1'
$probeOut = Join-Path $InstallDir 'probe.json'

$liveAction = New-ScheduledTaskAction -Execute $psExe -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$mainScript`" -Mode Live"
$dryRunAction = New-ScheduledTaskAction -Execute $psExe -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$mainScript`" -Mode DryRun"
$recoverAction = New-ScheduledTaskAction -Execute $psExe -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$mainScript`" -Mode Recover"
$probeAction = New-ScheduledTaskAction -Execute $psExe -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$probeScript`" -OutFile `"$probeOut`""

if ($EnableAutoStart) {
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
    Register-ScheduledTask -TaskName "$TaskPrefix-Live" -Action $liveAction -Trigger $trigger -Principal $principal -Settings $baseSettings -Force | Out-Null
} else {
    Register-ScheduledTask -TaskName "$TaskPrefix-Live" -Action $liveAction -Principal $principal -Settings $baseSettings -Force | Out-Null
}
Register-ScheduledTask -TaskName "$TaskPrefix-DryRun" -Action $dryRunAction -Principal $principal -Settings $baseSettings -Force | Out-Null
Register-ScheduledTask -TaskName "$TaskPrefix-Recover" -Action $recoverAction -Principal $principal -Settings $baseSettings -Force | Out-Null
Register-ScheduledTask -TaskName "$TaskPrefix-Probe" -Action $probeAction -Principal $principal -Settings $probeSettings -Force | Out-Null

Write-Host "Installed Parsec Auto HDR to $InstallDir"
Write-Host "Registered tasks: $TaskPrefix-Live (AutoStart=$($EnableAutoStart.IsPresent)), $TaskPrefix-DryRun, $TaskPrefix-Recover, $TaskPrefix-Probe"

if ($StartNow) {
    Start-ScheduledTask -TaskName "$TaskPrefix-Live"
    Write-Host "Started $TaskPrefix-Live."
}
