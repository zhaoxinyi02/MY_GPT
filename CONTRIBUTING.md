# Contributing to Mac MCP

Thank you for helping improve Mac MCP. Bug reports, documentation fixes, security-minded tool additions, and focused pull requests are welcome.

## Before opening an issue

- Search existing issues and discussions.
- Remove MCP path secrets, frp tokens, SSH details, usernames, private paths, and unrelated logs.
- For connection problems, include which layer fails: local health, frpc, Nginx/HTTPS, MCP initialization, tool discovery, or a tool call.
- Use the issue forms so maintainers receive reproducible information.

## Development

Requirements: Apple Silicon Mac, macOS 13+, and Xcode Command Line Tools.

```bash
git clone https://github.com/zhaoxinyi02/MY_GPT.git
cd MY_GPT
bash scripts/build-native-app.sh
codesign --verify --deep --strict "dist/Mac MCP.app"
```

The build downloads a pinned arm64 `frpc` archive and verifies its SHA-256 checksum. Local credentials and runtime state are ignored and must never be added to Git.

## Pull requests

1. Fork the repository and create a focused branch.
2. Follow the existing Swift and SwiftUI patterns.
3. Keep tool permissions truthful and default-deny new mutation surfaces.
4. Update English and Simplified Chinese docs when user-facing behavior changes.
5. Build the app and run the checks in the pull request template.
6. Explain security impact, migration impact, and manual validation.

Pull requests should not bundle generated `dist/`, local `.env`, server configuration, binaries, or screenshots containing a full MCP URL.

## Tool changes

New tools must have bounded inputs and outputs, an explicit read/write classification, policy enforcement, redacted audit behavior, and tests or a reproducible validation procedure. Generic root shells and force-push tools are out of scope.

## 中文说明

欢迎提交 Bug、文档修正和小而清晰的 PR。提交前请删除 MCP 私有路径、frp Token、SSH 信息、用户名和私人文件路径。涉及用户界面的改动请同步更新英文与简体中文文档；新增工具必须说明权限边界、审计行为和验证方法。
