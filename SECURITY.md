# Security Policy

## Supported versions

Security fixes are provided for the latest published release and the default branch.

## Reporting a vulnerability

Do not open a public issue for a vulnerability or suspected credential exposure. Use GitHub's private vulnerability reporting for this repository. If that is unavailable, contact the maintainer through the address listed on the GitHub profile without including secrets in the first message.

Include the affected version, impact, minimal reproduction, and suggested mitigation. Remove real MCP URLs, frp tokens, SSH keys, Keychain values, cookies, and private file contents.

## Deployment model

Mac MCP is a powerful local agent runtime. Its security depends on all of these layers:

- `127.0.0.1:8765` remains local-only.
- A user-operated frpc/frps tunnel carries traffic to a public server.
- Nginx terminates publicly trusted HTTPS.
- A long random MCP path segment acts as a bearer credential.
- Runtime permission levels and ABAC policy constrain tools.
- Secret values live in macOS Keychain and audit details are redacted.

Authentication is intentionally configured as `None` in ChatGPT and Claude because the private path is the credential. Anyone who learns the full URL may call the endpoint while the tunnel is online. Rotate the private URL immediately after accidental disclosure.

## Safe defaults

- Use `safe` or `workspace` initially.
- Keep write and command tools disabled until needed.
- Set the smallest useful workspace root.
- Never expose port `8765` directly.
- Keep frps and Nginx patched.
- Restrict SSH, use a firewall, and protect server backups.
- Review audit records and agent diffs.
- Use unrestricted mode only for a short, supervised task.

The application does not claim a dedicated low-privilege account or UID-based `pf` isolation unless those controls are actually configured on the host.
