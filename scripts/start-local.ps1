param(
  [string]$WorkspaceRoot = "D:\MY_GPT",
  [string]$HostName = "127.0.0.1",
  [int]$Port = 8765,
  [int]$RestartDelaySeconds = 5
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
PROTECTED_PATHS=.env,.env.example,.git,cloud_server_key
PROTECTED_BASENAMES=.env,.env.example,cloud_server_key
ALLOW_OUTSIDE_WORKSPACE_READ=true
ALLOW_OUTSIDE_WORKSPACE_WRITE=true
COMMAND_RESTRICT_TO_WORKSPACE=false
DISABLE_COMMAND_BLOCKLIST=true
"@ | Set-Content -Encoding UTF8 ".env"
  Write-Host "Created .env with a fresh ACTION_TOKEN."
}

$env:LOCAL_SERVER_RESTART_DELAY_MS = [string]($RestartDelaySeconds * 1000)
node scripts/local-supervisor.mjs
