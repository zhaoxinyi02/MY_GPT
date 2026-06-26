param(
  [string]$ConfigPath = (Join-Path (Resolve-Path (Join-Path $PSScriptRoot "..")).Path "config\frpc.toml"),
  [int]$RestartDelaySeconds = 5
)

$ErrorActionPreference = "Stop"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$frpcPath = Join-Path $repoRoot "bin\frp\frpc.exe"

if (-not (Test-Path $frpcPath)) {
  throw "frpc.exe not found at $frpcPath"
}

if (-not (Test-Path $ConfigPath)) {
  throw "frpc config not found at $ConfigPath"
}

while ($true) {
  & $frpcPath -c $ConfigPath
  Write-Host "frpc exited. Restarting in $RestartDelaySeconds seconds..."
  Start-Sleep -Seconds $RestartDelaySeconds
}
