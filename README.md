# Local Codex GPT Action

This project exposes a token-protected local REST API that a Custom GPT can call through GPT Actions. It lets the GPT work on local files and run PowerShell commands on the computer.

## What It Does

- Lists, reads, writes, edits, creates, and deletes files under `WORKSPACE_ROOT`; when enabled, absolute paths outside the workspace are also allowed.
- Runs PowerShell commands with configurable working-directory restrictions, timeout, output limits, and optional dangerous-command blocking.
- Applies unified diff patches through `git apply` after path validation.
- Serves an OpenAPI 3.1 schema at `/openapi.json` for Custom GPT Actions.
- Provides SSH reverse-tunnel scripts for the Hong Kong server.

## Security Defaults

- All mutating and command endpoints require a Bearer token.
- By default, paths cannot escape `WORKSPACE_ROOT`; this deployment intentionally enables broader local access in `.env`.
- `.env`, `.env.example`, `cloud_server_key`, configured `PROTECTED_PATHS`, and configured `PROTECTED_BASENAMES` are hidden from the Action API.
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

## Reverse Tunnel Through The Hong Kong Server

Keep the local server running, then open a second PowerShell window:

```powershell
.\scripts\start-tunnel.ps1
```

This maps the server's `127.0.0.1:18080` to your local `127.0.0.1:8765`.

To check local status:

```powershell
.\scripts\status.ps1
```

## Windows Autostart

Install autostart for the local server and the reconnecting SSH tunnel:

```powershell
.\scripts\install-autostart.ps1
```

The installer first tries Windows Scheduled Tasks. If local policy denies that, it falls back to Startup folder launchers under your user profile. Both methods start the local API and the SSH tunnel after Windows login.

Remove them later with:

```powershell
.\scripts\uninstall-autostart.ps1
```

Autostart logs are written under `tmp/` when the selected startup method supports redirection.

## GPT Action Confirmations

The OpenAPI schema marks read-only operations such as file listing, file reads, health checks, and git status as non-consequential. Mutating operations such as writes, deletes, patch application, and arbitrary command execution remain consequential. ChatGPT may still ask for confirmation depending on its current product policy, but the schema is configured to reduce prompts for safe read-only calls while preserving guardrails for risky actions.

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

## API Endpoints

- `GET /health`
- `GET /openapi.json`
- `POST /api/fs/list`
- `POST /api/fs/read`
- `POST /api/fs/write`
- `POST /api/fs/replace`
- `POST /api/fs/mkdir`
- `POST /api/fs/delete`
- `POST /api/fs/apply-patch`
- `POST /api/git/status`
- `POST /api/command/run`

## Notes

GPT Actions are the right fit for a Custom GPT calling your private API. Apps SDK/MCP is better when you want a ChatGPT app with its own UI component.
