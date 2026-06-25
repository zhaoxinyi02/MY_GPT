param(
  [string]$PublicBaseUrl
)

$ErrorActionPreference = "Stop"

if (-not $PublicBaseUrl) {
  throw "Usage: .\scripts\print-action-config.ps1 -PublicBaseUrl https://your.domain"
}

if (-not (Test-Path ".env")) {
  throw ".env not found. Run .\scripts\start-local.ps1 once first."
}

$envMap = @{}
Get-Content ".env" | ForEach-Object {
  if ($_ -match "^\s*#" -or $_ -notmatch "=") { return }
  $name, $value = $_ -split "=", 2
  $envMap[$name.Trim()] = $value.Trim()
}

Write-Host "Custom GPT Action authentication:"
Write-Host "  Authentication type: API Key"
Write-Host "  Auth type: Bearer"
Write-Host "  API key/token: $($envMap["ACTION_TOKEN"])"
Write-Host ""
Write-Host "OpenAPI schema URL:"
Write-Host "  $PublicBaseUrl/openapi.json"
