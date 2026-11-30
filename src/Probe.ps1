param(
    [string]$OutFile = ''
)

$ErrorActionPreference = 'Stop'
try {
    Add-Type -Path (Join-Path $PSScriptRoot 'DisplayHdr.cs')
    $snapshot = [pscustomobject]@{
        User = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        Session = (Get-Process -Id $PID).SessionId
        Console = [DisplayHdr]::WTSGetActiveConsoleSessionId()
        Targets = @([DisplayHdr]::Read())
    }
    $json = $snapshot | ConvertTo-Json -Depth 5
    if ([string]::IsNullOrWhiteSpace($OutFile)) {
        Write-Output $json
    } else {
        Set-Content -LiteralPath $OutFile -Value $json -Encoding UTF8
    }
} catch {
    if (-not [string]::IsNullOrWhiteSpace($OutFile)) {
        $errPath = Join-Path (Split-Path $OutFile -Parent) 'probe.error.txt'
        $_ | Out-String | Set-Content -LiteralPath $errPath -Encoding UTF8
    } else {
        Write-Error $_
    }
    exit 1
}
