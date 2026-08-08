<p align="center">
  <img src="app/assets/mac-mcp-app.png" width="128" alt="Mac MCP icon">
</p>

<h1 align="center">Mac MCP</h1>

<p align="center">A native macOS agent runtime that lets ChatGPT and Claude securely operate your Mac through MCP.</p>

<p align="center">
  <a href="README.zh-CN.md">简体中文</a> · English
</p>

<p align="center">
  <a href="https://github.com/zhaoxinyi02/MY_GPT/actions/workflows/ci.yml"><img src="https://github.com/zhaoxinyi02/MY_GPT/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/zhaoxinyi02/MY_GPT/releases/latest"><img src="https://img.shields.io/github/v/release/zhaoxinyi02/MY_GPT" alt="Release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/zhaoxinyi02/MY_GPT" alt="License"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-black" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Apple%20Silicon-arm64-blue" alt="Apple Silicon">
</p>

Mac MCP is a self-contained SwiftUI menu-bar application. It bundles a native Streamable HTTP MCP server and `frpc`, then exposes audited file, Git, job, terminal, system, and isolated coding-agent tools to supported AI clients. Python, Node.js, and Homebrew are not required at runtime.

![Mac MCP status overview](docs/images/app-overview.png)

> [!IMPORTANT]
> Mac MCP controls a real computer. Start with the `safe` or `workspace` permission level, use a long private MCP path secret, and never expose the local server directly to the Internet.

## Highlights

- Native SwiftUI application and menu-bar lifecycle
- ChatGPT and Claude use the same standards-based MCP URL
- 52 dynamic tools when write and command capabilities are enabled
- SQLite state and redacted audit logs with file mode `0600`
- macOS Keychain-backed secret storage
- Workspace-aware ABAC policy and time-limited unrestricted mode
- Persistent jobs and PTY sessions
- Optimistic file writes with SHA-256 checks, dry runs, and backups
- Codex agent tasks isolated in temporary Git worktrees
- No generic root shell and no force-push tool

## Architecture

```mermaid
flowchart LR
    A["ChatGPT / Claude"] -->|"HTTPS MCP"| B["Your domain + Nginx"]
    B --> C["frps on your public server"]
    C -->|"TCP + TLS tunnel"| D["Bundled frpc on your Mac"]
    D --> E["Native MCP runtime on 127.0.0.1:8765"]
    E --> F["Policy · Audit · Jobs · PTY · Files · Git · Agents"]
```

## Requirements

- Apple Silicon Mac running macOS 13 or newer
- A Linux server with a public IPv4 address
- A domain or subdomain with an A record pointing to that server
- HTTPS with a publicly trusted certificate
- Inbound TCP ports `80`, `443`, and an frps port such as `7000`
- ChatGPT or Claude access that supports custom remote MCP connectors

The public server is required because cloud-hosted ChatGPT and Claude cannot connect to `localhost` or a private LAN address.

## Install

Download `Mac-MCP-v3.0.0-arm64.zip` from the [latest release](https://github.com/zhaoxinyi02/MY_GPT/releases/latest), extract it, and move `Mac MCP.app` to `/Applications`.

The first public build is ad-hoc signed rather than notarized. If macOS blocks it after download:

```bash
xattr -dr com.apple.quarantine "/Applications/Mac MCP.app"
open "/Applications/Mac MCP.app"
```

## Recommended setup: ask an agent

The easiest setup is to let a trusted coding agent read the deployment guide and configure the server with you. Give the agent this prompt:

```text
Read https://raw.githubusercontent.com/zhaoxinyi02/MY_GPT/master/docs/SETUP.md
and help me deploy Mac MCP end to end. Ask me for every required value before
changing anything. Never print or commit my private keys, frp token, or MCP path
secret. Back up existing server configuration and verify each layer after setup.
```

You will still need to provide your own server IP, SSH connection details, domain, workspace path, and desired permission level. See the complete [English setup guide](docs/SETUP.md) or [简体中文配置教程](docs/SETUP.zh-CN.md).

## Connect clients

After the app shows four green status indicators, copy the MCP URL from the app.

- **ChatGPT:** Settings → Apps & Connectors → Advanced settings → Developer mode → Create app. Set Server URL to the copied URL and Authentication to `None`.
- **Claude:** Settings → Connectors → Add custom connector. Name it `Mac MCP`, paste the URL, and leave OAuth fields empty.

The random path segment is a bearer credential. Do not share screenshots containing the full URL. Disconnect and reconnect a client after changing the URL or tool set.

## Build from source

Requirements: Xcode command-line tools and an Internet connection for the pinned `frpc` download.

```bash
git clone https://github.com/zhaoxinyi02/MY_GPT.git
cd MY_GPT
bash scripts/build-native-app.sh
ditto "dist/Mac MCP.app" "/Applications/Mac MCP.app"
```

The build script verifies the SHA-256 checksum of `frpc` v0.70.0 and never bundles your local `.env`, server address, or token.

## Security

Read [SECURITY.md](SECURITY.md) before enabling mutation or command tools. The dedicated `_macmcp_agent` account and UID-based `pf` rules are reported as active only when they are actually configured. See [CONTRIBUTING.md](CONTRIBUTING.md) for development and pull requests.

## License

Mac MCP is released under the [MIT License](LICENSE). Bundled frp components retain their upstream Apache-2.0 license; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
