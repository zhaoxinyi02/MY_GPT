param(
  [switch]$PrintConfig
)

$ErrorActionPreference = "Stop"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$envPath = Join-Path $repoRoot ".env"

if (-not (Test-Path $envPath)) {
  throw ".env not found. Start the local service once first."
}

$bytes = New-Object byte[] 24
[Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
$secret = [Convert]::ToBase64String($bytes).TrimEnd("=").Replace("+", "-").Replace("/", "_")

$lines = Get-Content $envPath
$found = $false
$updated = foreach ($line in $lines) {
  if ($line -match "^MCP_PATH_SECRET=") {
    $found = $true
    "MCP_PATH_SECRET=$secret"
  } else {
    $line
  }
}

if (-not $found) {
  $updated += "MCP_PATH_SECRET=$secret"
}

Set-Content -Encoding UTF8 $envPath $updated

Write-Host "MCP_PATH_SECRET rotated. Restart the local service for the new URL to take effect."

if ($PrintConfig) {
  & "$PSScriptRoot\print-mcp-app-config.ps1"
}
