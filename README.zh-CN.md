<p align="center">
  <img src="app/assets/mac-mcp-app.png" width="128" alt="Mac MCP 图标">
</p>

<h1 align="center">Mac MCP</h1>

<p align="center">让 ChatGPT 与 Claude 通过 MCP 安全操作你的 Mac 的原生 Agent Runtime。</p>

<p align="center">
  简体中文 · <a href="README.md">English</a>
</p>

<p align="center">
  <a href="https://github.com/zhaoxinyi02/MY_GPT/actions/workflows/ci.yml"><img src="https://github.com/zhaoxinyi02/MY_GPT/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/zhaoxinyi02/MY_GPT/releases/latest"><img src="https://img.shields.io/github/v/release/zhaoxinyi02/MY_GPT" alt="Release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/zhaoxinyi02/MY_GPT" alt="License"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-black" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Apple%20Silicon-arm64-blue" alt="Apple Silicon">
</p>

Mac MCP 是一个自包含的 SwiftUI 菜单栏应用。它内置原生 Streamable HTTP MCP Server 和 `frpc`，向支持 MCP 的 AI 提供经过审计的文件、Git、任务、终端、系统和隔离编码 Agent 工具。运行时不依赖 Python、Node.js 或 Homebrew。

![Mac MCP 状态总览](docs/images/app-overview.png)

> [!IMPORTANT]
> Mac MCP 操作的是真实电脑。建议从“安全档”或“工作区档”开始，使用足够长的私有 MCP 路径密钥，绝不要把本地端口直接暴露到公网。

## 主要能力

- 原生 SwiftUI 界面与菜单栏后台运行
- ChatGPT 和 Claude 共用同一个标准 MCP 地址
- 开启写入和命令权限后动态提供 52 个工具
- SQLite 状态库与落盘前脱敏的审计记录，数据库权限 `0600`
- Secret 存储于 macOS Keychain
- 工作区 ABAC 策略与限时“无限制档”
- 可持久化 Job Manager 与 PTY 会话
- 文件写入支持 SHA-256 并发校验、dry-run 和备份
- Codex Agent 在临时 Git worktree 中隔离执行
- 不提供通用 root shell，也不提供 force-push 工具

## 架构

```mermaid
flowchart LR
    A["ChatGPT / Claude"] -->|"HTTPS MCP"| B["你的域名 + Nginx"]
    B --> C["公网服务器上的 frps"]
    C -->|"TCP + TLS 隧道"| D["Mac MCP 内置 frpc"]
    D --> E["127.0.0.1:8765 原生 Runtime"]
    E --> F["策略 · 审计 · 任务 · PTY · 文件 · Git · Agent"]
```

## 必要条件

- Apple Silicon Mac，macOS 13 或更高版本
- 一台具有公网 IPv4 的 Linux 服务器
- 一个 A 记录指向该服务器的域名或子域名
- 受公开信任的 HTTPS 证书
- 服务器开放 `80`、`443` 和一个 frps 端口，例如 `7000`
- ChatGPT 或 Claude 账号支持自定义远程 MCP Connector

公网服务器不是可选项：云端 ChatGPT 和 Claude 无法访问你的 `localhost` 或家庭局域网地址。

## 安装

从 [最新 Release](https://github.com/zhaoxinyi02/MY_GPT/releases/latest) 下载 `Mac-MCP-v3.0.0-arm64.zip`，解压后把 `Mac MCP.app` 放入“应用程序”。

首个公开版本使用 ad-hoc 签名，尚未进行 Apple Notarization。如果 macOS 阻止启动：

```bash
xattr -dr com.apple.quarantine "/Applications/Mac MCP.app"
open "/Applications/Mac MCP.app"
```

## 推荐配置方式：交给 Agent

最省事的方式是让你信任的编码 Agent 阅读教程并陪你完成服务器配置。把下面这段话发给 Agent：

```text
请阅读 https://raw.githubusercontent.com/zhaoxinyi02/MY_GPT/master/docs/SETUP.zh-CN.md
并帮我从零部署 Mac MCP。任何修改前先向我询问缺少的参数；不要输出、提交或上传
我的 SSH 私钥、frp Token 和 MCP 路径密钥；修改服务器配置前先备份，并逐层验证部署结果。
```

你仍需自行提供公网服务器 IP、SSH 连接信息、域名、Mac 工作区路径和希望使用的权限档位。完整步骤见[简体中文配置教程](docs/SETUP.zh-CN.md)，英文版见 [Setup Guide](docs/SETUP.md)。

## 连接 ChatGPT 与 Claude

应用四项状态全部变绿后，点击“复制”获取完整 MCP 地址。

- **ChatGPT：**设置 → Apps & Connectors → Advanced settings → Developer mode → Create app。Server URL 填复制的地址，Authentication 选择 `None`。
- **Claude：**Settings → Connectors → Add custom connector。名称填写 `Mac MCP`，粘贴地址，OAuth 相关字段留空。

URL 中的随机路径相当于 Bearer 凭据，不要分享包含完整地址的截图。修改地址或工具列表后，需要在客户端断开并重新连接。

## 从源码构建

需要 Xcode Command Line Tools，以及用于下载锁定版本 `frpc` 的网络连接。

```bash
git clone https://github.com/zhaoxinyi02/MY_GPT.git
cd MY_GPT
bash scripts/build-native-app.sh
ditto "dist/Mac MCP.app" "/Applications/Mac MCP.app"
```

构建脚本会校验 `frpc` v0.70.0 的 SHA-256，且不会把你本机的 `.env`、服务器地址或 Token 打入安装包。

## 安全与参与

开启写入或命令工具前请阅读 [SECURITY.md](SECURITY.md)。独立 `_macmcp_agent` 账户和 UID `pf` 规则只有真正配置后才会显示为生效。参与开发、提交 Issue 或 PR 请查看 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 开源许可

Mac MCP 使用 [MIT License](LICENSE)。内置 frp 保留上游 Apache-2.0 许可，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
