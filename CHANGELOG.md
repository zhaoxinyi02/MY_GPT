# Changelog

All notable changes are documented here. This project follows [Semantic Versioning](https://semver.org/).

## [3.0.1] - 2026-08-09

### Changed

- Simplified Chinese is now the default GitHub README
- The app no longer renders any part of the private MCP URL; the complete address is available only through the copy button
- Updated the public application screenshot to match the privacy-safe interface

## [3.0.0] - 2026-08-08

### Added

- Native SwiftUI macOS control center and menu-bar app
- Native Streamable HTTP MCP server with 52 dynamic tools
- SQLite persistence, Keychain secret storage, ABAC policy, events, and redacted audit logs
- Persistent jobs, PTY sessions, asset reads, workspace inspection, and isolated Codex agent tasks
- Bundled and checksum-verified frpc reverse tunnel
- ChatGPT and Claude connector guidance
- User-configurable public HTTPS endpoint and safe release templates

### Security

- No generic root shell or force-push tool
- Protected path checks, bounded output, command policy, dry runs, optimistic file writes, and backups
- Permission levels: safe, workspace, trusted, and time-limited unrestricted
