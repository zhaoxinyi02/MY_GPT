# Mac MCP 配置教程

本文专门按“让 Agent 帮你配置”的方式编写。你可以让可信的编码 Agent 执行命令，但公网资源、凭据和安全变更必须由电脑所有者提供并确认。

## 1. 先准备这些参数

| 参数 | 示例 | 说明 |
|---|---|---|
| 公网服务器 IPv4 | `203.0.113.10` | 必须能接收公网入站流量 |
| SSH 连接方式 | `root@203.0.113.10:22` | 也可以使用有 sudo 权限的账户 |
| SSH 私钥路径 | `~/.ssh/id_ed25519` | 绝不能复制到本仓库 |
| MCP 域名 | `mcp.example.com` | 推荐使用独立子域名 |
| frps 端口 | `7000` | 服务器防火墙需要放行 |
| Nginx 上游端口 | `18080` | 尽量只允许服务器本机访问 |
| Mac 工作区 | `/Users/alice/Projects` | 越小越安全 |
| 权限档位 | `safe` 或 `workspace` | 不要一开始就选 unrestricted |

生成两份不同的随机密钥：

```bash
openssl rand -hex 32  # frp 认证 Token
openssl rand -base64 32 | tr -d '/+=' | cut -c1-40  # MCP 私有路径
```

这两项都属于凭据。不要发到 Issue、日志、截图、共享的 Shell 历史或 Git 提交中。

## 2. DNS 与防火墙

1. 给 MCP 域名添加 A 记录，指向公网服务器 IPv4。
2. 等待 `dig +short mcp.example.com` 返回正确地址。
3. 放行服务器入站 TCP `80`、`443` 和选定的 frps 端口。
4. 不要在路由器或服务器防火墙上直接暴露 Mac 的 `8765` 端口。

## 3. 在公网服务器安装 frps

从 [fatedier/frp](https://github.com/fatedier/frp/releases) 安装匹配版本。把 `config/examples/frps.toml.example` 复制到服务器，例如 `/etc/frp/frps.toml`，替换 Token，并设置权限 `0600`。

systemd 服务示例：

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

启动并检查：

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now frps
sudo systemctl status frps
```

确认 frps 端口正在监听。排查时也不要把 Token 打印出来。

## 4. 配置 Nginx 与 HTTPS

使用服务器发行版的软件源安装 Nginx 和 Certbot。参考 `config/examples/nginx.conf.example`，替换真实域名并启用站点。

申请受公开信任的证书，例如：

```bash
sudo certbot --nginx -d mcp.example.com
sudo nginx -t
sudo systemctl reload nginx
```

最终连接地址格式：

```text
https://mcp.example.com/mcp/<private-secret>
```

Nginx 把 HTTPS 请求转发到 `127.0.0.1:18080`；只有 Mac 隧道在线时，frps 才能把该端口转到 Mac。

## 5. 安装并配置 Mac 应用

1. 从 Release 安装 `Mac MCP.app`，或从源码构建。
2. 打开应用的“公网隧道”。
3. “公网 HTTPS 地址”填写 `https://mcp.example.com`，末尾不要加 `/`。
4. 填写服务器地址、frps 端口、frp Token、本地端口 `8765` 和远端端口 `18080`。
5. 点击“保存并重启隧道”。
6. 在“功能权限”选择安全档或工作区档；需要时在 Runtime `.env` 中设置较小的工作区。
7. 首次使用前更新一次私有 MCP 地址。

运行数据位于：

```text
~/Library/Application Support/MYGPTControlPanel/runtime/
```

其中 `.env`、`config/frpc.toml`、SQLite 数据库和 Keychain 内容都必须保密。

## 6. 逐层验证

```bash
# Mac 本地 Runtime
curl -fsS http://127.0.0.1:8765/health

# 公网入口
curl -fsS https://mcp.example.com/health

# 服务器服务
sudo systemctl is-active frps nginx
```

应用中的本地 Runtime、公网 HTTPS、frpc 隧道、MCP 协议应该全部变绿。网络重连期间短暂警告是正常的；持续红色需要继续排查。

## 7. 连接 ChatGPT 和 Claude

在应用中复制完整 MCP 地址。

### ChatGPT

进入 Settings → Apps & Connectors → Advanced settings，开启 Developer mode 并创建 App。Server URL 粘贴该地址，Authentication 选择 `None`。

### Claude

进入 Settings → Connectors → Add custom connector。粘贴地址，OAuth Client ID 和 Secret 留空。每个需要使用的会话中还要启用该 Connector。

让客户端调用 `runtime_diagnostics`，确认 `apiVersion` 为 `3.0`；先测试只读工具，再考虑开启写入和命令权限。

## 8. Agent 必须遵守的执行约定

1. 缺少参数时询问用户，不能编造 IP、域名或路径。
2. 修改 DNS、防火墙、Nginx、frps 或应用配置前先展示变更计划。
3. 为服务器现有配置创建带时间戳的备份。
4. 在本地生成密钥，避免把值输出到对话和日志。
5. 不读取无关的 SSH 私钥、浏览器数据、Cookie 或 Keychain 值。
6. 重载服务前先执行配置语法检查。
7. 验证本地健康、隧道、公网 HTTPS、MCP 初始化、`tools/list` 和一次只读调用。
8. 如实报告未启用的安全控制。
9. 除非电脑所有者明确要求，否则保持 unrestricted 关闭。

## 常见问题

- **Nginx 返回 502：**frpc 已断开、frps 未监听，或远端端口不一致。
- **TLS 报错：**检查 DNS、证书链、服务器时间和防火墙。
- **已连接但没有工具：**服务器稳定后断开并重新连接客户端，并用 MCP SDK 校验 `tools/list`。
- **状态在绿色和警告之间变化：**检查 `tmp/frpc.log`、本地代理/VPN 规则，以及到 frps 端口的长连接质量。
- **macOS 阻止应用：**先核对 Release 校验和，再移除 quarantine。
