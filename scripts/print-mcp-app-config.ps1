param(
  [string]$PublicBaseUrl = "https://gpt.lansuan.cc"
)

$ErrorActionPreference = "Stop"

$envPath = Join-Path (Resolve-Path (Join-Path $PSScriptRoot "..")).Path ".env"
if (-not (Test-Path $envPath)) {
  throw ".env not found. Start the local service once first."
}

$envMap = @{}
Get-Content $envPath | ForEach-Object {
  if ($_ -match "=" -and $_ -notmatch "^\s*#") {
    $name, $value = $_ -split "=", 2
    $envMap[$name.Trim()] = $value.Trim()
  }
}

if (-not $envMap["MCP_PATH_SECRET"]) {
  throw "MCP_PATH_SECRET is missing from .env"
}

$base = $PublicBaseUrl.TrimEnd("/")
Write-Host "ChatGPT App server URL:"
Write-Host "$base/mcp/$($envMap["MCP_PATH_SECRET"])"
Write-Host ""
Write-Host "If the UI asks for an SSE URL, use:"
Write-Host "$base/sse/$($envMap["MCP_PATH_SECRET"])"
Write-Host ""
Write-Host "Authentication: None"
