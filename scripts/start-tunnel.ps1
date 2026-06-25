param(
  [string]$KeyPath = ".\cloud_server_key",
  [string]$Server = "root@154.12.16.173",
  [int]$ServerSshPort = 22489,
  [int]$RemotePort = 18080,
  [int]$LocalPort = 8765,
  [int]$ReconnectDelaySeconds = 5,
  [switch]$SkipRemotePortCleanup
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $KeyPath)) {
  throw "SSH key not found: $KeyPath"
}

$resolvedKey = (Resolve-Path $KeyPath).Path

Write-Host "Opening reverse tunnel:"
Write-Host "  remote 127.0.0.1:$RemotePort -> local 127.0.0.1:$LocalPort"
Write-Host "Keep this terminal open while using the GPT Action. The tunnel reconnects automatically."

function Clear-RemoteForwardPort {
  if ($SkipRemotePortCleanup) {
    return
  }

  ssh -i $resolvedKey -p $ServerSshPort `
    -o BatchMode=yes `
    -o ConnectTimeout=10 `
    $Server "fuser -k $RemotePort/tcp >/dev/null 2>&1 || true" 2>$null | Out-Null
}

Clear-RemoteForwardPort

while ($true) {
  ssh -i $resolvedKey -p $ServerSshPort `
    -o ServerAliveInterval=30 `
    -o ServerAliveCountMax=3 `
    -o ExitOnForwardFailure=yes `
    -N -R "127.0.0.1:$RemotePort`:127.0.0.1:$LocalPort" $Server

  $exitCode = $LASTEXITCODE
  Write-Host "Tunnel exited with code $exitCode. Reconnecting in $ReconnectDelaySeconds seconds..."
  Clear-RemoteForwardPort
  Start-Sleep -Seconds $ReconnectDelaySeconds
}
