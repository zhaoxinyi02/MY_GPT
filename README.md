# Local Codex GPT Action

This project exposes a token-protected local REST API that a Custom GPT can call through GPT Actions. It lets the GPT work inside a bounded workspace, read and edit files, and run PowerShell commands.

## What It Does

- Lists, reads, writes, edits, creates, and deletes files under `WORKSPACE_ROOT`.
- Runs PowerShell commands with a bounded working directory, timeout, output limits, and basic dangerous-command blocking.
- Applies unified diff patches through `git apply` after path validation.
- Serves an OpenAPI 3.1 schema at `/openapi.json` for Custom GPT Actions.
- Provides SSH reverse-tunnel scripts for the Hong Kong server.

## Security Defaults

- All mutating and command endpoints require a Bearer token.
- Paths cannot escape `WORKSPACE_ROOT`.
- `.env`, `.env.example`, `cloud_server_key`, and configured `PROTECTED_PATHS` are hidden from the Action API.
- The workspace root cannot be deleted.
- Command output is truncated.
- Obviously destructive commands are blocked, but this is still powerful. Only use this from a Custom GPT you control.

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
