param(
  [string]$PublicBaseUrl,
  [string]$OutputPath = "tmp\openapi.json"
)

$ErrorActionPreference = "Stop"

if (-not $PublicBaseUrl) {
  throw "Usage: .\scripts\export-openapi.ps1 -PublicBaseUrl https://your.domain.example"
}

$schema = Invoke-RestMethod http://127.0.0.1:8765/openapi.json
$schema.servers = @(@{ url = $PublicBaseUrl })

$parent = Split-Path $OutputPath -Parent
if ($parent) {
  New-Item -ItemType Directory -Force $parent | Out-Null
}

$schema | ConvertTo-Json -Depth 100 | Set-Content -Encoding UTF8 $OutputPath
Write-Host "Wrote $OutputPath"
