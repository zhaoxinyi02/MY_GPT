# Mac MCP 首发博客素材

## 推荐标题

**我把自己的 Mac 做成了 ChatGPT 和 Claude 都能调用的 MCP Runtime，现在开源了**

备选标题：

- Mac MCP v3 开源：让 ChatGPT 和 Claude 安全操作你的 Mac
- 不再套 Python 壳：一个原生 Swift 写的 macOS MCP 控制中心
- 给 AI 一双受控的手：Mac MCP 的设计与开源

## 正文

这段时间我一直在做一个很具体的工具：让 ChatGPT 和 Claude 能通过 MCP 调用我自己的 Mac。

它不是把一个 Shell 端口直接扔到公网，也不是在 Python 界面外面套一层壳。现在开源的 Mac MCP v3 是一个原生 SwiftUI 菜单栏应用，MCP Server、权限策略、审计、任务系统、PTY、SQLite 状态库、Keychain 凭据和公网隧道都集成在应用里。关闭窗口后它会留在菜单栏后台运行，真正退出应用才停止本地 Runtime。

为什么要做它？

云端 AI 很聪明，但默认看不到你的本地项目、文件和运行环境。让它直接拥有无限制 Shell 又过于危险。我想要的是中间那一层：能力是真实的，权限是可见的，行为有记录，危险操作有边界。

Mac MCP 目前在开启完整权限后提供 52 个动态工具，包括电脑健康状态、文件和项目检索、Git、并发安全写入、持久任务、PTY 会话、资源读取，以及隔离的 Codex Agent 任务。Agent 修改代码时会进入临时 Git worktree，只有查看 diff 并批准后才应用回原工作区。Runtime 不提供通用 root shell，也没有 force-push 工具。

安全方面，我没有把 UI 开关做成“看起来像安全”。SQLite 文件使用 `0600` 权限，Secret 放在 macOS Keychain，审计信息落盘前脱敏，写文件支持 SHA-256 并发校验、dry-run 和备份。独立低权限账户、UID 防火墙这类没有实际配置的能力，界面会明确显示未启用。

ChatGPT 和 Claude 都运行在云端，所以部署仍需要一台有公网 IPv4 的 Linux 服务器、一个域名和 HTTPS。公网服务器运行 Nginx 与 frps，Mac 应用内置 frpc，通过 TCP+TLS 把 `127.0.0.1:8765` 的原生 MCP Runtime 安全转发出去。随机 MCP 路径本身就是私有凭据。

为了降低配置门槛，我把教程写成了适合 Agent 阅读和执行的格式。你可以直接告诉 Codex、Claude Code 或其他可信编码 Agent：读取仓库里的配置教程，先向我询问服务器 IP、SSH、域名、端口和工作区，然后帮我逐层部署并验证。教程明确要求 Agent 不得输出或提交私钥和 Token，修改服务器前必须备份。

第一个公开版本是 v3.0.0，目前优先支持 Apple Silicon 和 macOS 13 以上系统。应用使用 ad-hoc 签名，暂时还没有 Apple Notarization，这是首发版本最明显的限制。后面我希望继续完善签名分发、更多架构支持、权限策略和社区工具贡献。

项目地址：<https://github.com/zhaoxinyi02/MY_GPT>

如果你也在研究 AI Agent 如何安全地操作真实电脑，欢迎试用、提 Issue 或提交 PR。比起再做一个聊天窗口，我更感兴趣的是怎样给 AI 一双真正可控、可审计的手。

## 短版动态

Mac MCP v3 开源了：原生 SwiftUI 菜单栏应用，让 ChatGPT 和 Claude 通过标准 MCP 调用你的 Mac。内置 52 个动态工具、SQLite 审计、Keychain、持久 Job/PTY、工作区权限和隔离 Codex Agent，公网通过 frpc + Nginx + HTTPS 接入。首版支持 Apple Silicon/macOS 13+。

项目：<https://github.com/zhaoxinyi02/MY_GPT>

## 推荐标签

`#MCP` `#ChatGPT` `#Claude` `#AIAgent` `#macOS` `#SwiftUI` `#开源` `#开发工具`
