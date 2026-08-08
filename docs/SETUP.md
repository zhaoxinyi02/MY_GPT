# Mac MCP Setup Guide

This guide is intentionally agent-friendly. A trusted coding agent may execute the steps, but the human owner must supply infrastructure values and approve security-sensitive changes.

## 1. Required inputs

Collect these values before making changes:

| Value | Example | Notes |
|---|---|---|
| Public server IPv4 | `203.0.113.10` | Must accept inbound Internet traffic |
| SSH target | `root@203.0.113.10:22` | A sudo-capable account is sufficient |
| SSH private key path | `~/.ssh/id_ed25519` | Never copy it into this repository |
| MCP domain | `mcp.example.com` | A dedicated subdomain is recommended |
| frps port | `7000` | Must be allowed by the server firewall |
| Nginx upstream port | `18080` | Bind only on the server loopback path where possible |
| Mac workspace | `/Users/alice/Projects` | Start with the narrowest practical directory |
| Permission level | `safe` or `workspace` | Do not start with unrestricted |

Generate two different random secrets:

```bash
openssl rand -hex 32  # frp authentication token
openssl rand -base64 32 | tr -d '/+=' | cut -c1-40  # MCP private path
```

Treat both as credentials. Do not paste them into issues, logs, screenshots, shell history shared with others, or Git commits.

## 2. DNS and firewall

1. Create an A record for the MCP domain pointing to the public server IPv4.
2. Wait until `dig +short mcp.example.com` returns that address.
3. Allow inbound TCP `80`, `443`, and the chosen frps port.
4. Do not expose Mac MCP's local port `8765` on the router or server firewall.

## 3. Install frps on the public server

Install the matching frp release from [fatedier/frp](https://github.com/fatedier/frp/releases). Copy `config/examples/frps.toml.example` to a protected server path such as `/etc/frp/frps.toml`, replace the token, and set mode `0600`.

Example systemd unit:

```ini
[Unit]
Description=frp server for Mac MCP
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/frps -c /etc/frp/frps.toml
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
```

Then run:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now frps
sudo systemctl status frps
```

Verify that the frps port is listening. Do not print the token while diagnosing.

## 4. Configure Nginx and HTTPS

Install Nginx and Certbot using the server distribution's packages. Adapt `config/examples/nginx.conf.example` for the real domain and enable the site.

Issue a publicly trusted certificate, for example:

```bash
sudo certbot --nginx -d mcp.example.com
sudo nginx -t
sudo systemctl reload nginx
```

The final request path is:

```text
https://mcp.example.com/mcp/<private-secret>
```

Nginx forwards HTTPS traffic to `127.0.0.1:18080`. frps owns that port only while the Mac tunnel is connected.

## 5. Install and configure the Mac app

1. Install `Mac MCP.app` from the release or build it from source.
2. Open **Public Tunnel** in the app.
3. Set Public HTTPS URL to `https://mcp.example.com` with no trailing slash.
4. Set server address, frps port, frp token, local port `8765`, and remote port `18080`.
5. Save and restart the tunnel.
6. Open **Feature Permissions**, choose `safe` or `workspace`, and select a narrow workspace in the runtime `.env` if needed.
7. Rotate the private MCP URL once before first use.

Runtime configuration is stored under:

```text
~/Library/Application Support/MYGPTControlPanel/runtime/
```

Keep `.env`, `config/frpc.toml`, the SQLite database, and Keychain entries private.

## 6. Validate every layer

Run checks from the relevant machine:

```bash
# Mac local runtime
curl -fsS http://127.0.0.1:8765/health

# Public endpoint
curl -fsS https://mcp.example.com/health

# Server services
sudo systemctl is-active frps nginx
```

The app should show green for Local Runtime, Public HTTPS, frpc Tunnel, and MCP Protocol. A brief warning during network reconnection is normal; repeated red status needs investigation.

## 7. Connect ChatGPT and Claude

Copy the full MCP URL from the app.

### ChatGPT

Open Settings → Apps & Connectors → Advanced settings, enable Developer mode, and create an app. Paste the URL and select `None` for authentication.

### Claude

Open Settings → Connectors → Add custom connector. Paste the URL and leave OAuth Client ID and Secret empty. Enable the connector in the conversation where it should be used.

Ask the client to call `runtime_diagnostics`. Confirm `apiVersion` is `3.0`, then test a read-only tool before enabling mutations.

## 8. Agent execution contract

An agent following this guide must:

1. Ask for missing inputs instead of inventing infrastructure values.
2. Display a change plan before touching DNS, firewall, Nginx, frps, or app configuration.
3. Back up existing server files with timestamps.
4. Generate secrets locally and avoid echoing their values.
5. Never read unrelated SSH keys, browser data, cookies, or Keychain values.
6. Run syntax checks before reloading services.
7. Validate local health, tunnel health, public HTTPS, MCP initialization, `tools/list`, and one read-only call.
8. Report inactive security controls honestly.
9. Leave unrestricted mode disabled unless the owner explicitly requests it.

## Troubleshooting

- **502 from Nginx:** frpc is disconnected, frps is not listening, or the remote port differs.
- **TLS error:** DNS, certificate chain, server time, or firewall is incorrect.
- **Client connects but shows no tools:** reconnect the client after the server is stable and verify `tools/list` with the MCP SDK.
- **Status alternates between green and warning:** check `tmp/frpc.log`, local proxy/VPN rules, and long-lived TCP connectivity to the frps port.
- **App blocked by macOS:** remove quarantine only after verifying the release checksum.
