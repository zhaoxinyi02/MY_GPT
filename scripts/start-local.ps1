param(
  [string]$WorkspaceRoot = "D:\MY_GPT",
  [string]$HostName = "127.0.0.1",
  [int]$Port = 8765
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path ".env")) {
  $token = & "$PSScriptRoot\new-token.ps1"
  @"
PORT=$Port
HOST=$HostName
WORKSPACE_ROOT=$WorkspaceRoot
ACTION_TOKEN=$token
MAX_READ_BYTES=200000
MAX_COMMAND_OUTPUT_BYTES=200000
COMMAND_TIMEOUT_MS=30000
"@ | Set-Content -Encoding UTF8 ".env"
  Write-Host "Created .env with a fresh ACTION_TOKEN."
}

Get-Content ".env" | ForEach-Object {
  if ($_ -match "^\s*#" -or $_ -notmatch "=") { return }
  $name, $value = $_ -split "=", 2
  [Environment]::SetEnvironmentVariable($name.Trim(), $value.Trim(), "Process")
}

npm start
