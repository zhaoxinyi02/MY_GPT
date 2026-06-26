# ChatGPT Apps / MCP Upgrade Plan

## Decision

Keep the current GPT Action runtime as the production path, and add a separate ChatGPT Apps / MCP path as the next major upgrade.

Do not replace the current Action with an unauthenticated MCP app. This runtime can read, write, delete files, and run commands across `D:\` and other absolute paths. A public MCP endpoint for that capability must have OAuth and per-tool permission controls before it is enabled.

## Why Apps Are Worth Adding

ChatGPT Apps use MCP. An app exposes tools through an MCP server, and can optionally render a UI component inside ChatGPT. This is a better long-term fit for a computer-manager experience because it can provide:

- Native ChatGPT app discovery through the Apps / Connectors UI.
- Tool annotations and permission levels that ChatGPT can use when deciding whether to ask for confirmation.
- Optional interactive UI for file search, command history, running tasks, logs, diffs, and status.
- A cleaner tool model than OpenAPI Actions, avoiding the GPT Builder schema parser issues that led to `argumentsJson`.

## Why Actions Stay For Now

The current Action path is already stable:

- Public HTTPS endpoint: `https://gpt.lansuan.cc/openapi.json`
- One operation: `runTool`
- Stable parameter format: `{ "category": "...", "tool": "...", "argumentsJson": "{}" }`
- Existing Bearer-token protection.
- frp-based remote access to the local runtime.

OpenAI currently treats Apps and Actions as separate GPT integration paths. A single GPT can use either Apps or Actions, not both at the same time. The practical architecture is therefore a dual-protocol backend with either:

- one private GPT that uses the current Action, and
- one ChatGPT app/connector that uses MCP,

or switching a GPT from Actions to Apps after the MCP path is mature.

## Target Architecture

```text
ChatGPT Custom GPT
  -> GPT Action
  -> https://gpt.lansuan.cc/openapi.json
  -> POST /api/tool
  -> existing dispatcher

ChatGPT App / Connector
  -> MCP over HTTPS
  -> https://gpt.lansuan.cc/mcp
  -> MCP tools
  -> same existing dispatcher
```

The existing internal tools stay the source of truth. MCP should call the same handlers that `POST /api/tool` uses, not reimplement file, git, command, task, or system logic.

## Recommended MCP Tool Surface

Start with a conservative, explicit MCP tool list instead of exposing one unrestricted generic tool.

Read tools:

- `computer_health`: calls `system.health`.
- `list_files`: calls `fs.list`.
- `read_file`: calls `fs.read`.
- `search_files`: calls `files.search`.
- `file_metadata`: calls `files.metadata`.
- `git_status`: calls `git.status`.
- `list_projects`: calls `projects.list`.
- `inspect_project`: calls `projects.inspect`.

Write / execution tools:

- `write_file`: calls `fs.write`.
- `replace_in_file`: calls `fs.replace`.
- `apply_patch`: calls `fs.applyPatch`.
- `run_command`: calls `command.run`.
- `start_task`: calls `tasks.start`.
- `stop_task`: calls `tasks.stop`.

Avoid exposing a public MCP `run_tool(category, tool, argumentsJson)` as the primary tool. It is convenient but too broad for ChatGPT's tool selection and permission model. Keep generic dispatch as an internal fallback only.

## Authentication Requirement

Before exposing `/mcp` publicly, implement OAuth for the MCP path.

Minimum required behavior:

- `GET /.well-known/oauth-protected-resource` advertises protected resource metadata.
- MCP tools that touch local data declare `securitySchemes`.
- Unauthenticated MCP calls return a challenge that lets ChatGPT start OAuth linking.
- The server verifies token issuer, audience, expiry, and scopes before executing tools.
- Scopes are split at least into:
  - `computer:read`
  - `computer:write`
  - `computer:command`

Do not reuse the existing Action Bearer token as a public MCP auth mechanism. It is fine for the current private Action, but Apps expect OAuth-style linking.

## UI Recommendation

Build the first app as a small interactive dashboard, not a full IDE.

Initial widget:

- Runtime status.
- Current workspace root and access scope.
- Recent operations log.
- Running background tasks.
- Quick file/project search results.

Later widget:

- File preview.
- Git diff view.
- Task logs.
- Command output viewer.
- One-click safe actions that call MCP tools from the widget.

The widget must never receive or render secrets. Treat `structuredContent`, `content`, `_meta`, and widget state as user-visible.

## Implementation Phases

### Phase 0: Keep Action Stable

Status: done in `0.4.1`.

- Keep `/api/tool`.
- Keep `/openapi.json`.
- Keep frp.
- Keep old `/api/tools/:category` compatibility endpoints.

### Phase 1: Refactor Dispatcher Boundary

Status: implemented in `0.5.0`.

Goal: make MCP reuse the existing runtime safely.

- Move dispatcher and tool handlers from `src/server.js` into a module such as `src/runtime-tools.js`.
- Keep `src/server.js` as the HTTP/API wrapper.
- Add unit-level validation for dispatcher return shapes and error codes.

### Phase 2: Add MCP Server Locally

Status: SDK-based read-only MCP endpoint implemented in `0.5.1`.

Goal: provide `http://127.0.0.1:8765/mcp` locally first.

- Register read-only MCP tools with explicit schemas and annotations.
- Protect MCP with a random path secret at `/mcp/<secret>` and `/sse/<secret>`.
- Test with a real `@modelcontextprotocol/sdk` Streamable HTTP client first; ChatGPT Developer Mode testing remains next.

### Phase 3: Add OAuth

Goal: make `/mcp` safe to expose at `https://gpt.lansuan.cc/mcp`.

- Implement OAuth metadata and token verification.
- Start with read-only scopes.
- Enable write and command scopes only after read-only works.

### Phase 4: Add UI Widget

Goal: improve usability beyond what Actions can offer.

- Register a `text/html;profile=mcp-app` UI resource.
- Render runtime status, task logs, file/project search, and operation logs.
- Set CSP domains precisely.

### Phase 5: ChatGPT App Setup

Goal: connect from ChatGPT Developer Mode.

- Server URL: `https://gpt.lansuan.cc/mcp`
- App name: `Local Computer Manager`
- Description: `Operate my private Windows computer through an authenticated MCP runtime.`
- Authentication: OAuth

## Recommended Current User Path

For now:

1. Keep using the Custom GPT Action.
2. Use the ChatGPT App connector with the private `/mcp/<secret>` URL for read-only workflows.
3. Rotate `MCP_PATH_SECRET` if the URL is exposed.
4. Add OAuth and scoped permissions before exposing write or command tools through MCP.

## Non-Goals

- Do not publish this app publicly.
- Do not expose `/mcp` without auth.
- Do not remove the current Action path.
- Do not let MCP bypass protected path checks.
- Do not make command execution anonymous or read-only.
