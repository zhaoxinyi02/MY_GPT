# Local Computer Manager Action Runtime

This project exposes a token-protected local REST API that a Custom GPT can call through GPT Actions. It is designed as a compact computer manager runtime: GPT Builder sees one explicit `runTool` Action, while the server keeps many internal tools behind `{ "category": "...", "tool": "...", "argumentsJson": "{}" }`.

## What It Does

- Exposes 2 OpenAPI operations: health plus one `runTool` router.
- Lists, reads, writes, edits, creates, deletes, and patches files.
- Runs PowerShell commands with timeout and output limits.
- Provides system diagnostics, recent-file search, metadata, exports, project discovery, background tasks, and operation logs.
- Serves an OpenAPI 3.1 schema at `/openapi.json` for Custom GPT Actions.
- Provides a ChatGPT Apps-ready read-only MCP endpoint at a private `/mcp/<secret>` URL.
- Provides frp tunnel scripts for the Hong Kong server, with the old SSH reverse-tunnel script kept as a fallback.

## Security Defaults

- All mutating and command endpoints require a Bearer token.
- By default, paths cannot escape `WORKSPACE_ROOT`; this deployment intentionally enables broader local access in `.env`.
- `.env`, `.env.example`, `.git`, `.ssh`, `cloud_server_key`, private key extensions, browser cookie/login files, configured `PROTECTED_PATHS`, and configured `PROTECTED_BASENAMES` are hidden from read/export/hash/delete/patch operations.
- The workspace root cannot be deleted.
- Command output is truncated.
- Obviously destructive commands can be blocked by default, but this deployment intentionally disables the command blocklist in `.env`. Only use this from a private GPT you control.

## Access Scope

The current local `.env` is configured for broad control:

```text
WORKSPACE_ROOT=D:\
ALLOW_OUTSIDE_WORKSPACE_READ=true
ALLOW_OUTSIDE_WORKSPACE_WRITE=true
COMMAND_RESTRICT_TO_WORKSPACE=false
DISABLE_COMMAND_BLOCKLIST=true
```

This means the Action can read and write paths across the computer when given absolute paths, and commands can run with arbitrary `cwd` values. The protected basename list still blocks direct Action access to sensitive files such as `.env` and `cloud_server_key`.

## Runtime API

OpenAPI intentionally exposes one GPT Action operation only:

- `POST /api/tool`

The GPT Action schema exposes this stable request shape:

```json
{
  "category": "files",
  "tool": "toolName",
  "argumentsJson": "{}"
}
```

The backend also accepts an `arguments` object for compatibility, but GPT Builder should use `argumentsJson`.

Important tools:

- `fs`: `list`, `read`, `write`, `replace`, `mkdir`, `delete`, `applyPatch`
- `git`: `status`, `diff`, `log`
- `command`: `run`
- `system`: `health`, `processes`, `startup`, `services`, `ports`, `network`, `diskUsage`, `toolchain`
- `files`: `search`, `metadata`, `recent`, `export`, `listExports`, `deleteExport`, `cleanupExpiredExports`
- `projects`: `list`, `inspect`, `gitStatusAll`
- `tasks`: `start`, `list`, `logs`, `stop`
- `ops`: `catalog`, `log`

All tool failures return JSON in the shape `{ "ok": false, "error": "...", "code": "..." }`.

## Local Setup

```powershell
npm install
.\scripts\start-local.ps1
```

The first run creates `.env` with a random `ACTION_TOKEN`.

Local health check:

```powershell
Invoke-RestMethod http://127.0.0.1:8765/health
```

## frp Tunnel Through The Hong Kong Server

The primary public connection uses frp:

```powershell
.\scripts\start-frpc.ps1
```

This maps the server's `127.0.0.1:18080` to your local `127.0.0.1:8765`. Nginx on the Hong Kong server proxies `https://gpt.lansuan.cc` to that local server-side port.

The local frp client binary is stored under ignored `bin/frp/`, and the live token config is stored under ignored `config/frpc.toml`.

To check local status:

```powershell
.\scripts\status.ps1
```

## Windows Autostart

Install autostart for the local server and the reconnecting frp client:

```powershell
.\scripts\install-autostart.ps1
```

The installer first tries Windows Scheduled Tasks. If local policy denies that, it falls back to Startup folder launchers under your user profile. Both methods start the local API and the frp client after Windows login.

Remove them later with:

```powershell
.\scripts\uninstall-autostart.ps1
```

Autostart logs are written under `tmp/` when the selected startup method supports redirection.

## GPT Action Confirmations

The OpenAPI schema marks `runTool` as consequential because the single endpoint can read, write, edit files, and run commands. ChatGPT may ask for confirmation depending on its current product policy.

## ChatGPT Apps / MCP Preview

This project now has a ChatGPT Apps-ready MCP endpoint protected by a random path secret:

```powershell
.\scripts\print-mcp-app-config.ps1
```

Use the printed server URL in ChatGPT's **New app** dialog. If the UI asks for authentication, choose **None**. The URL itself contains a private random path segment from `.env`.

The MCP endpoint currently exposes read-only tools only. Do not expose write or command tools through MCP until OAuth and scoped permissions are implemented.

If the MCP URL is ever exposed, rotate it and restart the local service:

```powershell
.\scripts\rotate-mcp-secret.ps1 -PrintConfig
```

## Desktop Control Panel

A Windows desktop control panel is available at:

```text
dist\MYGPT-ControlPanel.exe
```

It provides:

- Tray icon background resident mode.
- Local/public/frp/MCP/GPT Action status checks.
- Copy and rotate ChatGPT App MCP links.
- Copy GPT Action OpenAPI link.
- Toggle MCP, write-file tools, command tools, and local access scope flags.
- Restart local service and frp.
- Install or remove Windows login autostart.
- View recent runtime logs.

After changing feature toggles or rotating the MCP link, restart the local service from the control panel.

## HTTPS Requirement

Custom GPT Actions normally need a public HTTPS endpoint. The Hong Kong server IP alone is not enough for a trusted TLS certificate. Point a domain name to `154.12.16.173`, then run:

```powershell
.\scripts\setup-remote-nginx.ps1 -Domain your.domain.example
```

After that, your public schema URL should be:

```text
https://your.domain.example/openapi.json
```

This workspace is currently configured and verified at:

```text
https://gpt.lansuan.cc/openapi.json
```

## Configure The Custom GPT

1. Open ChatGPT and create or edit a GPT.
2. Go to **Configure**.
3. Add an **Action**.
4. Authentication:
   - Type: `API Key`
   - Auth type: `Bearer`
   - Token: read from `.env` as `ACTION_TOKEN`
5. Import the schema from:

```text
https://your.domain.example/openapi.json
```

For the current setup, use:

```text
https://gpt.lansuan.cc/openapi.json
```

You can print the values with:

```powershell
.\scripts\print-action-config.ps1 -PublicBaseUrl https://your.domain.example
```

If schema import by URL fails, export a copy and paste it into the GPT Builder:

```powershell
.\scripts\export-openapi.ps1 -PublicBaseUrl https://your.domain.example
```

## Suggested GPT Instructions

Use the second-version instructions in:

```text
docs/gpt-instructions-v2.md
```

## Local Validation

```powershell
cd D:\MY_GPT
npm run check
```

With the local server running:

```powershell
$envMap=@{}
Get-Content .env | % { if ($_ -match '=' -and $_ -notmatch '^\s*#') { $n,$v=$_ -split '=',2; $envMap[$n.Trim()]=$v.Trim() } }
$headers = @{ Authorization = "Bearer $($envMap['ACTION_TOKEN'])" }

Invoke-RestMethod http://127.0.0.1:8765/health

$body = @{ category="ops"; tool="catalog"; argumentsJson="{}" } | ConvertTo-Json -Depth 5
Invoke-RestMethod http://127.0.0.1:8765/api/tool -Method Post -Headers $headers -ContentType "application/json" -Body $body

$body = @{ category="files"; tool="recent"; argumentsJson='{"roots":["MY_GPT"],"extensions":["js","md","json"],"maxResults":5,"maxDepth":3,"maxVisited":2000}' } | ConvertTo-Json -Depth 8
Invoke-RestMethod http://127.0.0.1:8765/api/tool -Method Post -Headers $headers -ContentType "application/json" -Body $body

$body = @{ category="system"; tool="toolchain"; argumentsJson="{}" } | ConvertTo-Json -Depth 5
Invoke-RestMethod http://127.0.0.1:8765/api/tool -Method Post -Headers $headers -ContentType "application/json" -Body $body
```

## Notes

GPT Actions are the current stable path for a Custom GPT calling your private API. ChatGPT Apps / MCP are the better long-term path when you want a native ChatGPT app, tool permissions, and an optional UI component. The recommended upgrade route and current MCP preview status are documented in:

```text
docs/chatgpt-apps-upgrade-plan.md
```
