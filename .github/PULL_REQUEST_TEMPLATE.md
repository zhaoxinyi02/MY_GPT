## What changed

<!-- Describe the focused change and why it is needed. -->

## Security and permissions

- [ ] No secrets, private MCP URLs, user data, or local server configuration are included.
- [ ] New or changed tools have explicit permission, policy, bounds, and audit behavior.
- [ ] This change does not silently broaden filesystem, command, network, or root access.

## Validation

- [ ] `bash scripts/build-native-app.sh`
- [ ] `codesign --verify --deep --strict "dist/Mac MCP.app"`
- [ ] Relevant local and public MCP behavior was tested.
- [ ] English and Simplified Chinese documentation was updated when needed.

## Screenshots or logs

<!-- Redact secrets, usernames, private paths, tokens, and full MCP URLs. -->
