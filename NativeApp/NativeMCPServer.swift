import CryptoKit
import Darwin
import Foundation
import Network
import UniformTypeIdentifiers

struct MCPConfiguration {
    let root: URL
    let workspace: URL
    let publicBaseURL: String
    let secret: String
    let enabled: Bool
    let writeTools: Bool
    let commandTools: Bool
    let allowOutsideRead: Bool
    let allowOutsideWrite: Bool
    let restrictCommands: Bool
    let disableCommandBlocklist: Bool
    let permissionLevel: String
    let unrestrictedExpiresAt: String?

    static func load(root: URL) -> MCPConfiguration {
        let env = EnvironmentFile.read(at: root.appendingPathComponent(".env"))
        func flag(_ key: String, default fallback: Bool = false) -> Bool {
            guard let value = env[key], !value.isEmpty else { return fallback }
            return ["1", "true", "yes", "on"].contains(value.lowercased())
        }
        let workspacePath = NSString(string: env["WORKSPACE_ROOT"] ?? NSHomeDirectory()).expandingTildeInPath
        return MCPConfiguration(
            root: root,
            workspace: URL(fileURLWithPath: workspacePath, isDirectory: true).standardizedFileURL,
            publicBaseURL: (env["PUBLIC_BASE_URL"] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/")),
            secret: env["MCP_PATH_SECRET"] ?? "",
            enabled: flag("ENABLE_MCP", default: true),
            writeTools: flag("ENABLE_MCP_WRITE_TOOLS"),
            commandTools: flag("ENABLE_MCP_COMMAND_TOOLS"),
            allowOutsideRead: flag("ALLOW_OUTSIDE_WORKSPACE_READ"),
            allowOutsideWrite: flag("ALLOW_OUTSIDE_WORKSPACE_WRITE"),
            restrictCommands: flag("COMMAND_RESTRICT_TO_WORKSPACE", default: true),
            disableCommandBlocklist: flag("DISABLE_COMMAND_BLOCKLIST"),
            permissionLevel: env["PERMISSION_LEVEL"] ?? "workspace",
            unrestrictedExpiresAt: env["UNRESTRICTED_EXPIRES_AT"]
        )
    }
}

final class NativeMCPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.lansuan.macmcp.server", qos: .userInitiated)
    private let workQueue = DispatchQueue(label: "com.lansuan.macmcp.tools", qos: .userInitiated, attributes: .concurrent)
    private let configuration: @Sendable () -> MCPConfiguration
    private var listener: NWListener?
    private let logURL: URL
    private let services: CoreServices

    init(root: URL, configuration: @escaping @Sendable () -> MCPConfiguration) {
        self.configuration = configuration
        self.logURL = root.appendingPathComponent("tmp/native-mcp.log")
        self.services = CoreServices(root: root, configuration: configuration)
    }

    func start(port: UInt16 = 8765) throws {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listenerPort = NWEndpoint.Port(rawValue: port)!
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: listenerPort)
        let newListener = try NWListener(using: parameters)
        newListener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.log("Native MCP server listening on 127.0.0.1:\(port)")
            case let .waiting(error): self?.log("Listener waiting: \(error)")
            case let .failed(error):
                self?.log("Listener failed: \(error)")
                self?.listener = nil
            default: break
            }
        }
        newListener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener = newListener
        newListener.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    func runtimeDiagnostics() -> [String: Any] { services.diagnostics() }
    func recentJobs() -> [[String: Any]] { services.jobs.list(limit: 50) }
    func recentAudit() -> [[String: Any]] { services.audit.list(limit: 100) }
    func clearAudit() { services.audit.clear(before: nil) }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [weak self] data, _, complete, error in
            guard let self else { return }
            var combined = buffer
            if let data { combined.append(data) }
            if let request = HTTPRequest.parse(combined) {
                self.respond(to: request, on: connection)
            } else if combined.count > 2_500_000 || complete || error != nil {
                self.send(status: 400, json: ["error": "Invalid HTTP request"], on: connection)
            } else {
                self.receive(on: connection, buffer: combined)
            }
        }
    }

    private func respond(to request: HTTPRequest, on connection: NWConnection) {
        let config = configuration()
        if request.method == "GET", request.path == "/health" {
            send(status: 200, json: health(config), on: connection)
            return
        }
        if request.method == "GET", ["/favicon.ico", "/icon.png", "/apple-touch-icon.png"].contains(request.path) {
            sendConnectorIcon(on: connection)
            return
        }
        if request.method == "GET", request.path == "/" {
            let html = """
            <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
            <title>Mac MCP</title><link rel="icon" type="image/png" href="/icon.png">
            <link rel="apple-touch-icon" href="/apple-touch-icon.png"></head>
            <body><h1>Mac MCP</h1><p>Native macOS MCP runtime for ChatGPT and Claude.</p></body></html>
            """
            send(status: 200, contentType: "text/html; charset=utf-8", body: Data(html.utf8), on: connection)
            return
        }
        let expectedPath = "/mcp/\(config.secret)"
        guard config.enabled, !config.secret.isEmpty, request.path == expectedPath else {
            send(status: 404, json: ["error": "Not found"], on: connection)
            return
        }
        if request.method == "GET" {
            send(status: 405, contentType: "application/json", body: Data("{\"error\":\"Use POST for Streamable HTTP\"}".utf8), headers: ["Allow": "POST"], on: connection)
            return
        }
        guard request.method == "POST",
              let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            send(status: 400, json: rpcError(id: NSNull(), code: -32700, message: "Parse error"), on: connection)
            return
        }
        let method = object["method"] as? String ?? "unknown"
        var sessionId = request.headers["mcp-session-id"]
        var clientId = services.clients.clientId(sessionId: sessionId)
        if method == "initialize" {
            let params = object["params"] as? [String: Any]
            let version = params?["protocolVersion"] as? String ?? "missing"
            let client = params?["clientInfo"] as? [String: Any]
            let clientName = client?["name"] as? String ?? "unknown"
            let clientVersion = client?["version"] as? String ?? "unknown"
            let registered = services.clients.register(name: clientName, version: clientVersion, userAgent: request.headers["user-agent"] ?? "unknown")
            sessionId = registered.sessionId
            clientId = registered.clientId
            log("initialize client=\(clientName) protocol=\(version) userAgent=\(request.headers["user-agent"] ?? "unknown")")
        }
        handleRPC(object, config: config, sessionId: sessionId, clientId: clientId, connection: connection)
    }

    private func handleRPC(_ request: [String: Any], config: MCPConfiguration, sessionId: String?, clientId: String?, connection: NWConnection) {
        let method = request["method"] as? String ?? ""
        let id = request["id"] ?? NSNull()
        switch method {
        case "initialize":
            let params = request["params"] as? [String: Any]
            let requestedVersion = params?["protocolVersion"] as? String ?? "2025-06-18"
            send(status: 200, json: rpcResult(id: id, result: [
                "protocolVersion": requestedVersion,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": [
                    "name": "mac-mcp", "title": "Mac MCP", "version": "3.0.0",
                    "icons": connectorIcons(config)
                ],
                "instructions": "Use these audited tools to inspect and operate this Mac. Mutations are constrained by the active workspace policy."
            ]), headers: sessionId.map { ["Mcp-Session-Id": $0] } ?? [:], on: connection)
        case "notifications/initialized", "notifications/cancelled":
            sendEmpty(status: 202, on: connection)
        case "ping":
            send(status: 200, json: rpcResult(id: id, result: [:]), on: connection)
        case "tools/list":
            let definitions = toolDefinitions(config)
            log("tools/list count=\(definitions.count)")
            send(status: 200, json: rpcResult(id: id, result: ["tools": definitions]), on: connection)
        case "tools/call":
            let params = request["params"] as? [String: Any] ?? [:]
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            workQueue.async { [weak self] in
                guard let self else { return }
                let toolResult = self.callTool(name, arguments: arguments, config: config, clientId: clientId)
                var publicResult = toolResult
                let customContent = publicResult.removeValue(forKey: "_mcpContent") as? [[String: Any]]
                let textData = try? JSONSerialization.data(withJSONObject: publicResult, options: [.prettyPrinted, .sortedKeys])
                let text = textData.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                let failed = publicResult["ok"] as? Bool == false
                let result: [String: Any] = [
                    "content": customContent ?? [["type": "text", "text": text]],
                    "structuredContent": publicResult,
                    "isError": failed
                ]
                self.log("tools/call \(name) \(failed ? "failed" : "ok")")
                self.send(status: 200, json: self.rpcResult(id: id, result: result), on: connection)
            }
        default:
            send(status: 200, json: rpcError(id: id, code: -32601, message: "Method not found"), on: connection)
        }
    }

    private func toolDefinitions(_ config: MCPConfiguration) -> [[String: Any]] {
        var tools: [[String: Any]] = [
            tool("runtime_diagnostics", "Runtime Diagnostics", "Inspect the real v3 runtime, persistence, sandbox, Keychain, and enforcement status.", [:], readOnly: true),
            tool("policy_check", "Policy Check", "Evaluate an action against the active ABAC workspace policy before attempting it.", [
                "subject": stringProperty("Calling subject."), "action": stringProperty("Action such as read, write, exec, git_commit, or privileged."), "resource": stringProperty("Path, command, or protected resource.")
            ], required: ["subject", "action", "resource"], readOnly: true),
            tool("client_list", "Client List", "List registered MCP client identities without exposing credentials.", [:], readOnly: true),
            tool("event_poll", "Event Poll", "Read unacknowledged runtime, job, approval, and policy events for this client.", ["limit": intProperty("Maximum events.", 1, 100)], readOnly: true),
            tool("event_ack", "Event Acknowledge", "Acknowledge events after handling them.", ["ids": arrayProperty("Event IDs.", itemType: "string")], required: ["ids"], readOnly: false),
            tool("audit_list", "Audit List", "Read redacted audit records. Secret values and environment values are never returned.", ["limit": intProperty("Maximum records.", 1, 500)], readOnly: true),
            tool("secret_list_metadata", "Secret Metadata", "List Keychain secret names and purposes without returning values.", [:], readOnly: true),
            tool("read_asset", "Read Asset", "Read an image or file as native MCP content when possible, with URI and hash metadata.", [
                "path": stringProperty("Asset path."), "maxBytes": intProperty("Maximum inline bytes.", 1, 5_000_000)
            ], required: ["path"], readOnly: true),
            tool("read_asset_chunk", "Read Asset Chunk", "Read a bounded base64 chunk when native asset content is not supported by the host.", [
                "path": stringProperty("Asset path."), "offset": intProperty("Byte offset.", 0, 2_000_000_000), "maxBytes": intProperty("Maximum chunk bytes.", 1, 1_000_000)
            ], required: ["path"], readOnly: true),
            tool("workspace_summary", "Workspace Summary", "Summarize the active workspace, languages, Git state, and available LSP servers.", [:], readOnly: true),
            tool("ide_active_file_guess", "IDE Active File", "Read coarse frontmost IDE window context without requiring an IDE plugin.", [:], readOnly: true),
            tool("computer_health", "Computer Health", "Use this when you need runtime, system, memory, disk, and process health.", [:], readOnly: true),
            tool("list_files", "List Files", "Use this when you need to list files in a directory.", [
                "path": stringProperty("Directory or file path."), "recursive": boolProperty("Recursively list descendants."), "maxEntries": intProperty("Maximum entries.", 1, 1000)
            ], readOnly: true),
            tool("read_file", "Read File", "Use this when you need to read a non-protected local file.", [
                "path": stringProperty("File path to read."), "maxBytes": intProperty("Maximum bytes to read.", 1, 2_000_000)
            ], required: ["path"], readOnly: true),
            tool("search_files", "Search Files", "Use this when you need to search file names with bounded traversal.", [
                "roots": arrayProperty("Root directories.", itemType: "string"), "query": stringProperty("Case-insensitive name query."),
                "extensions": arrayProperty("Extensions without dots.", itemType: "string"), "maxResults": intProperty("Maximum results.", 1, 500),
                "maxDepth": intProperty("Maximum traversal depth.", 0, 12)
            ], readOnly: true),
            tool("file_metadata", "File Metadata", "Use this when you need metadata for a non-protected file.", [
                "path": stringProperty("File path to inspect."), "includeHash": boolProperty("Include SHA-256 hash.")
            ], required: ["path"], readOnly: true),
            tool("git_status", "Git Status", "Use this when you need git status for a local repository.", [
                "cwd": stringProperty("Repository directory."), "porcelain": boolProperty("Return porcelain status.")
            ], readOnly: true),
            tool("list_projects", "List Projects", "Use this when you need to discover local projects with bounded traversal.", [
                "roots": arrayProperty("Root directories.", itemType: "string"), "maxDepth": intProperty("Maximum traversal depth.", 0, 8),
                "maxResults": intProperty("Maximum projects.", 1, 300), "includeGitStatus": boolProperty("Include git status.")
            ], readOnly: true),
            tool("inspect_project", "Inspect Project", "Use this when you need to inspect one local project.", [
                "path": stringProperty("Project directory."), "includeGitStatus": boolProperty("Include git status.")
            ], required: ["path"], readOnly: true)
        ]
        if config.writeTools {
            tools += [
                tool("write_file", "Write File", "Create or overwrite a workspace file with optional optimistic concurrency, dry-run, and backup.", ["path": stringProperty("File path."), "content": stringProperty("Text content."), "createDirs": boolProperty("Create parent directories."), "expectedSha256": stringProperty("Required current SHA-256 for concurrency protection."), "dryRun": boolProperty("Preview without writing."), "backup": boolProperty("Create a timestamped backup before writing.")], required: ["path", "content"], readOnly: false),
                tool("replace_in_file", "Replace In File", "Replace exact text with optional optimistic concurrency, dry-run, and backup.", ["path": stringProperty("File path."), "oldText": stringProperty("Exact text to replace."), "newText": stringProperty("Replacement text."), "replaceAll": boolProperty("Replace all occurrences."), "expectedSha256": stringProperty("Required current SHA-256."), "dryRun": boolProperty("Preview without writing."), "backup": boolProperty("Back up before writing.")], required: ["path", "oldText", "newText"], readOnly: false),
                tool("apply_patch", "Apply Patch", "Use this when you need to apply a git-style patch to local files.", ["patch": stringProperty("Unified diff patch text.")], required: ["patch"], readOnly: false)
                ,tool("secret_create", "Store Secret", "Store a secret in macOS Keychain. The audit log never records the value.", ["name": stringProperty("Reference name."), "value": stringProperty("Secret value."), "purpose": stringProperty("Human-readable purpose.")], required: ["name", "value"], readOnly: false)
                ,tool("secret_delete", "Delete Secret", "Delete a named secret from macOS Keychain.", ["name": stringProperty("Secret name.")], required: ["name"], readOnly: false)
                ,tool("client_revoke", "Revoke Client", "Revoke a registered MCP client identity and its active sessions.", ["clientId": stringProperty("Client ID.")], required: ["clientId"], readOnly: false)
                ,tool("audit_clear", "Clear Audit", "Delete redacted audit records, optionally before an ISO-8601 time.", ["before": stringProperty("Optional ISO-8601 cutoff.")], readOnly: false)
            ]
        }
        if config.commandTools {
            tools += [
                tool("run_command", "Run Shell Command", "Run a bounded foreground command under workspace policy.", ["command": stringProperty("Shell command."), "cwd": stringProperty("Working directory."), "timeoutMs": intProperty("Timeout in milliseconds.", 1000, 300000)], required: ["command"], readOnly: false),
                tool("job_start", "Start Job", "Start a persistent background job with bounded runtime and optional Keychain secret environment mapping.", ["command": stringProperty("Shell command."), "cwd": stringProperty("Working directory."), "timeoutSeconds": intProperty("Wall-clock timeout.", 1, 86400), "secretEnvironment": ["type": "object", "description": "Map environment variable names to Keychain secret names.", "additionalProperties": ["type": "string"]]], required: ["command"], readOnly: false),
                tool("job_status", "Job Status", "Read persistent job state.", ["jobId": stringProperty("Job ID.")], required: ["jobId"], readOnly: true),
                tool("job_logs", "Job Logs", "Read a bounded job log segment.", ["jobId": stringProperty("Job ID."), "offset": intProperty("Byte offset.", 0, 2_000_000_000), "maxBytes": intProperty("Maximum bytes.", 1, 1_000_000)], required: ["jobId"], readOnly: true),
                tool("job_input", "Job Input", "Write standard input to a running job.", ["jobId": stringProperty("Job ID."), "text": stringProperty("Input text."), "appendNewline": boolProperty("Append newline.")], required: ["jobId", "text"], readOnly: false),
                tool("job_pause", "Pause Job", "Suspend a running job with SIGSTOP.", ["jobId": stringProperty("Job ID.")], required: ["jobId"], readOnly: false),
                tool("job_resume", "Resume Job", "Resume a paused job with SIGCONT.", ["jobId": stringProperty("Job ID.")], required: ["jobId"], readOnly: false),
                tool("job_cancel", "Cancel Job", "Terminate a running background job.", ["jobId": stringProperty("Job ID.")], required: ["jobId"], readOnly: false),
                tool("job_list", "Job List", "List recent persisted jobs and agent tasks.", ["limit": intProperty("Maximum jobs.", 1, 200)], readOnly: true),
                tool("job_result", "Job Result", "Read final job state and bounded output.", ["jobId": stringProperty("Job ID.")], required: ["jobId"], readOnly: true),
                tool("job_artifacts", "Job Artifacts", "List files produced in the persistent job directory.", ["jobId": stringProperty("Job ID.")], required: ["jobId"], readOnly: true),
                tool("terminal_create", "Create Terminal", "Create a persistent PTY-backed shell broker session that survives Core restarts.", ["cwd": stringProperty("Working directory."), "shell": stringProperty("Shell executable.")], readOnly: false),
                tool("terminal_write", "Write Terminal", "Write input to a persistent terminal.", ["terminalId": stringProperty("Terminal ID."), "text": stringProperty("Input text."), "appendNewline": boolProperty("Append newline.")], required: ["terminalId", "text"], readOnly: false),
                tool("terminal_read", "Read Terminal", "Read terminal output from an offset.", ["terminalId": stringProperty("Terminal ID."), "offset": intProperty("Byte offset.", 0, 2_000_000_000), "maxBytes": intProperty("Maximum bytes.", 1, 1_000_000)], required: ["terminalId"], readOnly: true),
                tool("terminal_expect", "Expect Terminal", "Wait up to 30 seconds for a regular expression in terminal output.", ["terminalId": stringProperty("Terminal ID."), "pattern": stringProperty("Regular expression."), "offset": intProperty("Byte offset.", 0, 2_000_000_000), "timeoutSeconds": intProperty("Wait timeout.", 1, 30)], required: ["terminalId", "pattern"], readOnly: true),
                tool("terminal_resize", "Resize Terminal", "Set terminal rows and columns through the active PTY.", ["terminalId": stringProperty("Terminal ID."), "rows": intProperty("Rows.", 10, 300), "columns": intProperty("Columns.", 20, 500)], required: ["terminalId", "rows", "columns"], readOnly: false),
                tool("terminal_signal", "Signal Terminal", "Send INT, TERM, or KILL to a terminal process group.", ["terminalId": stringProperty("Terminal ID."), "signal": stringProperty("INT, TERM, or KILL.")], required: ["terminalId", "signal"], readOnly: false),
                tool("terminal_close", "Close Terminal", "Close a persistent terminal session.", ["terminalId": stringProperty("Terminal ID.")], required: ["terminalId"], readOnly: false),
                tool("terminal_list", "Terminal List", "List persistent terminal broker sessions and liveness.", [:], readOnly: true),
                tool("terminal_gc", "Terminal Cleanup", "Remove closed terminal records older than a bounded age.", ["maxAgeHours": intProperty("Age threshold.", 1, 168)], readOnly: false),
                tool("agent_task_start", "Start Agent Task", "Run Codex in an isolated temporary Git worktree using its native workspace-write sandbox.", ["prompt": stringProperty("Development task."), "cwd": stringProperty("Git repository."), "timeoutSeconds": intProperty("Wall-clock timeout.", 60, 86400)], required: ["prompt"], readOnly: false),
                tool("agent_task_status", "Agent Task Status", "Read agent task state.", ["taskId": stringProperty("Agent task ID.")], required: ["taskId"], readOnly: true),
                tool("agent_task_logs", "Agent Task Logs", "Read agent task output.", ["taskId": stringProperty("Agent task ID."), "offset": intProperty("Byte offset.", 0, 2_000_000_000), "maxBytes": intProperty("Maximum bytes.", 1, 1_000_000)], required: ["taskId"], readOnly: true),
                tool("agent_task_diff", "Agent Task Diff", "Generate the complete isolated worktree diff for local approval.", ["taskId": stringProperty("Agent task ID.")], required: ["taskId"], readOnly: true),
                tool("agent_task_approve", "Approve Agent Diff", "Apply an isolated agent diff back to the original workspace after explicit approval.", ["taskId": stringProperty("Agent task ID."), "expectedHead": stringProperty("Expected original Git HEAD.")], required: ["taskId", "expectedHead"], readOnly: false),
                tool("agent_task_cancel", "Cancel Agent Task", "Cancel an active agent task.", ["taskId": stringProperty("Agent task ID.")], required: ["taskId"], readOnly: false)
            ]
        }
        return tools
    }

    private func connectorIcons(_ config: MCPConfiguration) -> [[String: Any]] {
        guard config.publicBaseURL.hasPrefix("https://") else { return [] }
        return [["src": "\(config.publicBaseURL)/icon.png", "mimeType": "image/png", "sizes": ["1024x1024"]]]
    }

    private func tool(_ name: String, _ title: String, _ description: String, _ properties: [String: Any], required: [String] = [], readOnly: Bool) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": properties, "additionalProperties": false]
        if !required.isEmpty { schema["required"] = required }
        return [
            "name": name, "title": title, "description": description, "inputSchema": schema,
            "annotations": ["readOnlyHint": readOnly, "destructiveHint": !readOnly, "openWorldHint": name != "computer_health"]
        ]
    }

    private func stringProperty(_ description: String) -> [String: Any] { ["type": "string", "description": description] }
    private func boolProperty(_ description: String) -> [String: Any] { ["type": "boolean", "description": description] }
    private func intProperty(_ description: String, _ minimum: Int, _ maximum: Int) -> [String: Any] { ["type": "integer", "description": description, "minimum": minimum, "maximum": maximum] }
    private func arrayProperty(_ description: String, itemType: String) -> [String: Any] { ["type": "array", "description": description, "items": ["type": itemType]] }

    private func callTool(_ name: String, arguments: [String: Any], config: MCPConfiguration, clientId: String?) -> [String: Any] {
        do {
            switch name {
            case "runtime_diagnostics": return services.diagnostics()
            case "policy_check": return policyCheck(arguments)
            case "client_list": return ["ok": true, "clients": services.clients.list()]
            case "client_revoke" where config.writeTools:
                guard let id = arguments["clientId"] as? String else { throw MCPToolError("clientId is required") }
                services.clients.revoke(id); services.audit.record(clientId: clientId, subject: "mcp_tool:client_revoke", action: "revoke", resource: id, decision: "allow")
                return ["ok": true, "clientId": id, "revoked": true]
            case "event_poll": return ["ok": true, "events": services.events.poll(clientId: clientId, limit: arguments["limit"] as? Int ?? 50)]
            case "event_ack": return ["ok": true, "acknowledged": services.events.ack(ids: arguments["ids"] as? [String] ?? [])]
            case "audit_list": return ["ok": true, "records": services.audit.list(limit: arguments["limit"] as? Int ?? 100)]
            case "audit_clear" where config.writeTools:
                services.audit.clear(before: arguments["before"] as? String); return ["ok": true, "cleared": true]
            case "secret_list_metadata": return ["ok": true, "secrets": services.secrets.list()]
            case "secret_create" where config.writeTools:
                guard let secretName = arguments["name"] as? String, let value = arguments["value"] as? String else { throw MCPToolError("name and value are required") }
                try services.secrets.put(name: secretName, value: value, purpose: arguments["purpose"] as? String ?? "")
                services.audit.record(clientId: clientId, subject: "mcp_tool:secret_create", action: "secret_create", resource: secretName, decision: "allow", detail: ["value": "[REDACTED]"])
                return ["ok": true, "name": secretName, "storedIn": "macOS Keychain"]
            case "secret_delete" where config.writeTools:
                guard let secretName = arguments["name"] as? String else { throw MCPToolError("name is required") }
                services.secrets.delete(secretName); services.audit.record(clientId: clientId, subject: "mcp_tool:secret_delete", action: "secret_delete", resource: secretName, decision: "allow")
                return ["ok": true, "name": secretName, "deleted": true]
            case "read_asset": return try readAsset(arguments, config)
            case "read_asset_chunk": return try readAssetChunk(arguments, config)
            case "workspace_summary": return workspaceSummary(config)
            case "ide_active_file_guess": return ideActiveFileGuess()
            case "computer_health": return health(config)
            case "list_files": return try listFiles(arguments, config)
            case "read_file": return try readFile(arguments, config)
            case "search_files": return try searchFiles(arguments, config)
            case "file_metadata": return try metadata(arguments, config)
            case "git_status": return try gitStatus(arguments, config)
            case "list_projects": return try listProjects(arguments, config)
            case "inspect_project": return try inspectProject(arguments, config)
            case "write_file" where config.writeTools: return try writeFile(arguments, config, clientId: clientId)
            case "replace_in_file" where config.writeTools: return try replaceInFile(arguments, config, clientId: clientId)
            case "apply_patch" where config.writeTools: return try applyPatch(arguments, config, clientId: clientId)
            case "run_command" where config.commandTools: return try runCommand(arguments, config, clientId: clientId)
            case "job_start" where config.commandTools: return try startJob(arguments, config, clientId: clientId)
            case "job_status" where config.commandTools: return services.jobs.status(arguments["jobId"] as? String ?? "")
            case "job_logs" where config.commandTools: return services.jobs.logs(arguments["jobId"] as? String ?? "", offset: arguments["offset"] as? Int ?? 0, maxBytes: arguments["maxBytes"] as? Int ?? 200_000)
            case "job_input" where config.commandTools: return services.jobs.input(arguments["jobId"] as? String ?? "", text: arguments["text"] as? String ?? "", appendNewline: arguments["appendNewline"] as? Bool ?? true)
            case "job_pause" where config.commandTools: return services.jobs.signal(arguments["jobId"] as? String ?? "", signal: SIGSTOP, status: "paused")
            case "job_resume" where config.commandTools: return services.jobs.signal(arguments["jobId"] as? String ?? "", signal: SIGCONT, status: "running")
            case "job_cancel" where config.commandTools: return services.jobs.cancel(arguments["jobId"] as? String ?? "")
            case "job_list" where config.commandTools: return ["ok": true, "jobs": services.jobs.list(limit: arguments["limit"] as? Int ?? 50)]
            case "job_result" where config.commandTools: return services.jobs.result(arguments["jobId"] as? String ?? "")
            case "job_artifacts" where config.commandTools: return services.jobs.artifacts(arguments["jobId"] as? String ?? "")
            case "terminal_create" where config.commandTools: return try terminalCreate(arguments, config, clientId: clientId)
            case "terminal_write" where config.commandTools: return services.terminals.write(arguments["terminalId"] as? String ?? "", text: arguments["text"] as? String ?? "", appendNewline: arguments["appendNewline"] as? Bool ?? true, clientId: clientId)
            case "terminal_read" where config.commandTools: return services.terminals.read(arguments["terminalId"] as? String ?? "", offset: arguments["offset"] as? Int ?? 0, maxBytes: arguments["maxBytes"] as? Int ?? 200_000)
            case "terminal_expect" where config.commandTools: return services.terminals.expect(arguments["terminalId"] as? String ?? "", pattern: arguments["pattern"] as? String ?? "", offset: arguments["offset"] as? Int ?? 0, timeoutSeconds: arguments["timeoutSeconds"] as? Int ?? 10)
            case "terminal_resize" where config.commandTools: return services.terminals.resize(arguments["terminalId"] as? String ?? "", rows: arguments["rows"] as? Int ?? 24, columns: arguments["columns"] as? Int ?? 80, clientId: clientId)
            case "terminal_signal" where config.commandTools: return terminalSignal(arguments)
            case "terminal_close" where config.commandTools: return services.terminals.close(arguments["terminalId"] as? String ?? "")
            case "terminal_list" where config.commandTools: return ["ok": true, "terminals": services.terminals.list()]
            case "terminal_gc" where config.commandTools: return services.terminals.gc(maxAgeHours: arguments["maxAgeHours"] as? Int ?? 24)
            case "agent_task_start" where config.commandTools: return try agentTaskStart(arguments, config, clientId: clientId)
            case "agent_task_status" where config.commandTools: return services.jobs.status(arguments["taskId"] as? String ?? "")
            case "agent_task_logs" where config.commandTools: return services.jobs.logs(arguments["taskId"] as? String ?? "", offset: arguments["offset"] as? Int ?? 0, maxBytes: arguments["maxBytes"] as? Int ?? 200_000)
            case "agent_task_diff" where config.commandTools: return try agentTaskDiff(arguments, config)
            case "agent_task_approve" where config.commandTools: return try agentTaskApprove(arguments, config, clientId: clientId)
            case "agent_task_cancel" where config.commandTools: return services.jobs.cancel(arguments["taskId"] as? String ?? "")
            default: throw MCPToolError("Tool is unavailable or disabled: \(name)")
            }
        } catch {
            return ["ok": false, "error": error.localizedDescription, "code": "TOOL_ERROR"]
        }
    }

    private func policyCheck(_ args: [String: Any]) -> [String: Any] {
        let subject = args["subject"] as? String ?? "mcp_tool:policy_check"
        let action = args["action"] as? String ?? "policy_check"
        let resource = args["resource"] as? String ?? ""
        return ["ok": true, "decision": services.policy.check(subject: subject, action: action, resource: resource).dictionary]
    }

    private func enforce(subject: String, action: String, resource: String, clientId: String?) throws {
        let decision = services.policy.check(subject: subject, action: action, resource: resource)
        services.audit.record(clientId: clientId, subject: subject, action: action, resource: resource, decision: decision.allow ? "allow" : "deny", detail: decision.dictionary)
        if !decision.allow { throw MCPToolError("Policy denied: \(decision.reason)") }
        if decision.requireConfirm { throw MCPToolError("Local approval required: \(decision.reason)") }
    }

    private func readAsset(_ args: [String: Any], _ config: MCPConfiguration) throws -> [String: Any] {
        guard let input = args["path"] as? String else { throw MCPToolError("path is required") }
        let url = try resolve(input, config, write: false)
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
        guard values.isDirectory != true else { throw MCPToolError("Asset must be a file") }
        let size = values.fileSize ?? 0
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let data = try Data(contentsOf: url)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        var result: [String: Any] = ["ok": true, "format": "resource_uri", "uri": url.absoluteString, "mimeType": mime, "size": size, "sha256": hash]
        let maxBytes = min(max(args["maxBytes"] as? Int ?? 4_000_000, 1), 5_000_000)
        if mime.hasPrefix("image/"), data.count <= maxBytes {
            result["format"] = "native_image"
            result["_mcpContent"] = [["type": "image", "data": data.base64EncodedString(), "mimeType": mime]]
        } else {
            result["chunkCount"] = Int(ceil(Double(data.count) / Double(min(maxBytes, 1_000_000))))
            result["_mcpContent"] = [["type": "resource_link", "name": url.lastPathComponent, "uri": url.absoluteString, "mimeType": mime, "size": size, "description": "Local Mac asset. Use read_asset_chunk if the host cannot open this URI."]]
        }
        return result
    }

    private func readAssetChunk(_ args: [String: Any], _ config: MCPConfiguration) throws -> [String: Any] {
        guard let input = args["path"] as? String else { throw MCPToolError("path is required") }
        let url = try resolve(input, config, write: false)
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let offset = UInt64(max(args["offset"] as? Int ?? 0, 0)); try handle.seek(toOffset: offset)
        let maxBytes = min(max(args["maxBytes"] as? Int ?? 500_000, 1), 1_000_000)
        let data = try handle.read(upToCount: maxBytes) ?? Data()
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ["ok": true, "path": display(url, config), "offset": offset, "nextOffset": offset + UInt64(data.count), "eof": offset + UInt64(data.count) >= UInt64(size), "encoding": "base64", "data": data.base64EncodedString()]
    }

    private func workspaceSummary(_ config: MCPConfiguration) -> [String: Any] {
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL
        let roots = config.workspace.standardizedFileURL == home
            ? [home.appendingPathComponent("Documents").path, home.appendingPathComponent("Desktop").path]
            : [config.workspace.path]
        let scan = ProcessRunner.run("/usr/bin/find", roots + ["-type", "f"], timeout: 3)
        let paths = scan.output.split(whereSeparator: \.isNewline).prefix(5_000).map(String.init)
        var extensions: [String: Int] = [:]
        for path in paths { let ext = URL(fileURLWithPath: path).pathExtension.lowercased(); if !ext.isEmpty { extensions[ext, default: 0] += 1 } }
        let isGit = FileManager.default.fileExists(atPath: config.workspace.appendingPathComponent(".git").path)
        let git = isGit ? ProcessRunner.run("/usr/bin/git", ["status", "--short", "--branch"], cwd: config.workspace, timeout: 5) : (status: Int32(0), output: "Not a Git workspace")
        let lsps = ["sourcekit-lsp", "clangd", "rust-analyzer", "pyright", "typescript-language-server"].filter { ProcessRunner.findExecutable($0) != nil }
        return ["ok": true, "workspace": config.workspace.path, "fileCount": paths.count, "bounded": scan.status != 0 || paths.count >= 5_000, "topExtensions": extensions.sorted { $0.value > $1.value }.prefix(20).map { ["extension": $0.key, "count": $0.value] }, "gitStatus": git.output, "lspServers": lsps]
    }

    private func ideActiveFileGuess() -> [String: Any] {
        let script = "tell application \"System Events\" to tell first application process whose frontmost is true to return {name, name of front window}"
        let result = ProcessRunner.run("/usr/bin/osascript", ["-e", script], timeout: 5)
        let parts = result.output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ", ")
        return ["ok": result.status == 0, "application": parts.first ?? "", "windowTitle": parts.dropFirst().joined(separator: ", "), "precision": "window-title", "accessibilityRequired": result.status != 0]
    }

    private func startJob(_ args: [String: Any], _ config: MCPConfiguration, clientId: String?) throws -> [String: Any] {
        guard let command = args["command"] as? String, !command.isEmpty else { throw MCPToolError("command is required") }
        try enforce(subject: "job_manager", action: "exec", resource: command, clientId: clientId)
        let cwd = try resolve(args["cwd"] as? String ?? ".", config, write: false, protected: false, forceInside: true)
        return try services.jobs.start(arguments: ["-lc", command], cwd: cwd, timeout: TimeInterval(min(max(args["timeoutSeconds"] as? Int ?? 3600, 1), 86400)), clientId: clientId, label: services.audit.redact(command), secretEnvironment: args["secretEnvironment"] as? [String: String] ?? [:])
    }

    private func terminalCreate(_ args: [String: Any], _ config: MCPConfiguration, clientId: String?) throws -> [String: Any] {
        let cwd = try resolve(args["cwd"] as? String ?? ".", config, write: false, protected: false, forceInside: true)
        let shell = args["shell"] as? String ?? "/bin/zsh"
        guard ["/bin/zsh", "/bin/bash", "/bin/sh"].contains(shell) else { throw MCPToolError("Unsupported shell") }
        try enforce(subject: "pty_broker", action: "exec", resource: shell, clientId: clientId)
        return try services.terminals.create(cwd: cwd, shell: shell, clientId: clientId)
    }

    private func terminalSignal(_ args: [String: Any]) -> [String: Any] {
        let signalName = (args["signal"] as? String ?? "INT").uppercased()
        let value: Int32 = signalName == "KILL" ? SIGKILL : (signalName == "TERM" ? SIGTERM : SIGINT)
        return services.terminals.signal(args["terminalId"] as? String ?? "", signal: value)
    }

    private func agentTaskStart(_ args: [String: Any], _ config: MCPConfiguration, clientId: String?) throws -> [String: Any] {
        guard let prompt = args["prompt"] as? String, !prompt.isEmpty else { throw MCPToolError("prompt is required") }
        let original = try resolve(args["cwd"] as? String ?? ".", config, write: false, protected: false, forceInside: true)
        try enforce(subject: "agent_runner", action: "exec", resource: "codex agent in \(original.path)", clientId: clientId)
        let head = ProcessRunner.run("/usr/bin/git", ["rev-parse", "HEAD"], cwd: original, timeout: 10)
        guard head.status == 0 else { throw MCPToolError("Agent tasks require a Git repository") }
        let baseHead = head.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let worktree = services.root.appendingPathComponent("agent-worktrees", isDirectory: true).appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: worktree.deletingLastPathComponent(), withIntermediateDirectories: true)
        let create = ProcessRunner.run("/usr/bin/git", ["worktree", "add", "--detach", worktree.path, baseHead], cwd: original, timeout: 30)
        guard create.status == 0 else { throw MCPToolError("Unable to create isolated worktree: \(create.output)") }
        let codex = "/Applications/ChatGPT.app/Contents/Resources/codex"
        guard FileManager.default.isExecutableFile(atPath: codex) else { throw MCPToolError("Codex CLI is unavailable") }
        let guardedPrompt = "Work only in this isolated worktree. Do not commit, push, change remotes, or request elevated privileges. Complete the task and tests, then summarize the diff.\n\nTask:\n\(prompt)"
        let metadata: [String: Any] = ["provider": "codex", "originalCwd": original.path, "worktree": worktree.path, "baseHead": baseHead, "enforcement": "git-worktree + codex-workspace-write"]
        var result = try services.jobs.start(kind: "agent", executable: codex, arguments: ["exec", "--sandbox", "workspace-write", "--cd", worktree.path, "--skip-git-repo-check", "--color", "never", guardedPrompt], cwd: worktree, timeout: TimeInterval(min(max(args["timeoutSeconds"] as? Int ?? 7200, 60), 86400)), clientId: clientId, label: "Codex agent task", metadata: metadata, acceptsInput: false)
        result["taskId"] = result.removeValue(forKey: "jobId")
        result["isolation"] = metadata["enforcement"]
        return result
    }

    private func agentTaskDiff(_ args: [String: Any], _ config: MCPConfiguration) throws -> [String: Any] {
        let id = args["taskId"] as? String ?? ""
        let metadata = services.jobs.metadata(id)
        guard let worktree = metadata["worktree"] as? String, let base = metadata["baseHead"] as? String else { throw MCPToolError("Agent task metadata not found") }
        let result = ProcessRunner.run("/usr/bin/git", ["diff", "--binary", base], cwd: URL(fileURLWithPath: worktree), timeout: 30)
        return ["ok": result.status == 0, "taskId": id, "baseHead": base, "diff": result.output, "bytes": result.output.utf8.count]
    }

    private func agentTaskApprove(_ args: [String: Any], _ config: MCPConfiguration, clientId: String?) throws -> [String: Any] {
        let id = args["taskId"] as? String ?? ""
        let expected = args["expectedHead"] as? String ?? ""
        let metadata = services.jobs.metadata(id)
        guard let original = metadata["originalCwd"] as? String, let base = metadata["baseHead"] as? String, expected == base else { throw MCPToolError("expectedHead does not match the isolated task base") }
        let originalURL = URL(fileURLWithPath: original)
        let current = ProcessRunner.run("/usr/bin/git", ["rev-parse", "HEAD"], cwd: originalURL, timeout: 10).output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard current == expected else { throw MCPToolError("Original workspace HEAD changed; review a fresh diff") }
        try enforce(subject: "agent_runner", action: "write", resource: original, clientId: clientId)
        let diff = try agentTaskDiff(["taskId": id], config)
        guard let patch = diff["diff"] as? String, !patch.isEmpty else { return ["ok": true, "taskId": id, "applied": false, "reason": "No changes"] }
        let apply = ProcessRunner.run("/usr/bin/git", ["apply", "--3way", "--whitespace=nowarn", "-"], cwd: originalURL, input: Data(patch.utf8), timeout: 60)
        services.audit.record(clientId: clientId, subject: "agent_runner", action: "approve_diff", resource: original, decision: apply.status == 0 ? "allow" : "failed", detail: ["taskId": id, "bytes": patch.utf8.count])
        return ["ok": apply.status == 0, "taskId": id, "applied": apply.status == 0, "stdout": apply.output]
    }

    private func health(_ config: MCPConfiguration) -> [String: Any] {
        let process = ProcessInfo.processInfo
        let memory = ProcessRunner.run("/usr/bin/vm_stat", [])
        let disks = ProcessRunner.run("/bin/df", ["-k", "-P"])
        let processes = ProcessRunner.run("/bin/ps", ["-axo", "pid=,user=,%cpu=,rss=,comm=", "-r"])
        return [
            "ok": true, "version": "3.0.0", "apiVersion": "3.0", "runtime": "native-swift", "workspaceRoot": config.workspace.path,
            "host": process.hostName, "platform": "macOS \(process.operatingSystemVersionString) \(machineArchitecture())",
            "uptimeSeconds": process.systemUptime, "memory": ["vmStat": memory.output],
            "disks": disks.output.split(whereSeparator: \.isNewline).prefix(20).map(String.init),
            "topProcesses": processes.output.split(whereSeparator: \.isNewline).prefix(15).map(String.init)
        ]
    }

    private func listFiles(_ args: [String: Any], _ config: MCPConfiguration) throws -> [String: Any] {
        let path = try resolve(args["path"] as? String ?? ".", config, write: false)
        let recursive = args["recursive"] as? Bool ?? false
        let maxEntries = min(max(args["maxEntries"] as? Int ?? 100, 1), 1000)
        var entries: [[String: Any]] = []
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        if recursive {
            let enumerator = manager.enumerator(at: path, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let item = enumerator?.nextObject() as? URL, entries.count < maxEntries {
                if isProtected(item) { enumerator?.skipDescendants(); continue }
                entries.append(entry(item, config))
            }
        } else {
            entries = try manager.contentsOfDirectory(at: path, includingPropertiesForKeys: Array(keys), options: []).prefix(maxEntries).filter { !isProtected($0) }.map { entry($0, config) }
        }
        return ["ok": true, "path": display(path, config), "entries": entries, "truncated": entries.count >= maxEntries]
    }

    private func readFile(_ args: [String: Any], _ config: MCPConfiguration) throws -> [String: Any] {
        guard let input = args["path"] as? String else { throw MCPToolError("path is required") }
        let path = try resolve(input, config, write: false)
        let maxBytes = min(max(args["maxBytes"] as? Int ?? 200_000, 1), 2_000_000)
        let handle = try FileHandle(forReadingFrom: path)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        let truncated = data.count > maxBytes
        let content = String(data: data.prefix(maxBytes), encoding: .utf8) ?? data.prefix(maxBytes).base64EncodedString()
        return ["ok": true, "path": display(path, config), "content": content, "encoding": String(data: data.prefix(maxBytes), encoding: .utf8) == nil ? "base64" : "utf8", "truncated": truncated]
    }

    private func searchFiles(_ args: [String: Any], _ config: MCPConfiguration) throws -> [String: Any] {
        let roots = args["roots"] as? [String] ?? ["."]
        let query = (args["query"] as? String ?? "").lowercased()
        let extensions = Set((args["extensions"] as? [String] ?? []).map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) })
        let maxResults = min(max(args["maxResults"] as? Int ?? 100, 1), 500)
        let maxDepth = min(max(args["maxDepth"] as? Int ?? 4, 0), 12)
        var results: [[String: Any]] = []
        var visited = 0
        for root in roots.prefix(20) {
            let rootURL = try resolve(root, config, write: false)
            let rootComponents = rootURL.pathComponents.count
            let enumerator = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let item = enumerator?.nextObject() as? URL, results.count < maxResults, visited < 100_000 {
                visited += 1
                let depth = item.pathComponents.count - rootComponents
                if depth > maxDepth { enumerator?.skipDescendants(); continue }
                if isProtected(item) || skipDirectory(item.lastPathComponent) { enumerator?.skipDescendants(); continue }
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey])
                if values?.isDirectory == true { continue }
                let matchesQuery = query.isEmpty || item.lastPathComponent.lowercased().contains(query) || item.path.lowercased().contains(query)
                let ext = item.pathExtension.lowercased()
                if matchesQuery && (extensions.isEmpty || extensions.contains(ext)) { results.append(entry(item, config)) }
            }
        }
        return ["ok": true, "results": results, "visited": visited, "truncated": results.count >= maxResults]
    }

    private func metadata(_ args: [String: Any], _ config: MCPConfiguration) throws -> [String: Any] {
        guard let input = args["path"] as? String else { throw MCPToolError("path is required") }
        let path = try resolve(input, config, write: false)
        let values = try path.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey])
        var result: [String: Any] = ["ok": true, "path": display(path, config), "name": path.lastPathComponent, "extension": path.pathExtension, "type": values.isDirectory == true ? "directory" : "file", "size": values.fileSize ?? 0, "createdAt": iso(values.creationDate), "modifiedAt": iso(values.contentModificationDate)]
        if args["includeHash"] as? Bool == true, values.isDirectory != true {
            result["sha256"] = SHA256.hash(data: try Data(contentsOf: path)).compactMap { String(format: "%02x", $0) }.joined()
        }
        return result
    }

    private func gitStatus(_ args: [String: Any], _ config: MCPConfiguration) throws -> [String: Any] {
        let cwd = try resolve(args["cwd"] as? String ?? ".", config, write: false, protected: false, forceInside: config.restrictCommands)
        let commandArgs = args["porcelain"] as? Bool == true ? ["status", "--porcelain=v1", "--branch"] : ["status", "--short", "--branch"]
        let result = ProcessRunner.run("/usr/bin/git", commandArgs, cwd: cwd, timeout: 15)
        return ["ok": result.status == 0, "cwd": display(cwd, config), "stdout": result.output, "exitCode": result.status]
    }

    private func listProjects(_ args: [String: Any], _ config: MCPConfiguration) throws -> [String: Any] {
        let roots = args["roots"] as? [String] ?? ["."]
        let maxDepth = min(max(args["maxDepth"] as? Int ?? 3, 0), 8)
        let maxResults = min(max(args["maxResults"] as? Int ?? 100, 1), 300)
        let markers = Set(["package.json", "Package.swift", "Cargo.toml", "pyproject.toml", ".git"])
        var projects: [[String: Any]] = []
        for root in roots.prefix(20) {
            let rootURL = try resolve(root, config, write: false)
            let baseDepth = rootURL.pathComponents.count
            let enumerator = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
            var seen = Set<String>()
            while let item = enumerator?.nextObject() as? URL, projects.count < maxResults {
                let depth = item.pathComponents.count - baseDepth
                if depth > maxDepth + 1 { enumerator?.skipDescendants(); continue }
                if skipDirectory(item.lastPathComponent) { enumerator?.skipDescendants(); continue }
                if markers.contains(item.lastPathComponent) {
                    let project = item.deletingLastPathComponent()
                    guard seen.insert(project.path).inserted else { continue }
                    var record: [String: Any] = ["path": display(project, config), "name": project.lastPathComponent, "marker": item.lastPathComponent]
                    if args["includeGitStatus"] as? Bool == true { record["gitStatus"] = ProcessRunner.run("/usr/bin/git", ["status", "--short", "--branch"], cwd: project, timeout: 10).output }
                    projects.append(record)
                }
            }
        }
        return ["ok": true, "projects": projects, "truncated": projects.count >= maxResults]
    }

    private func inspectProject(_ args: [String: Any], _ config: MCPConfiguration) throws -> [String: Any] {
        guard let input = args["path"] as? String else { throw MCPToolError("path is required") }
        let path = try resolve(input, config, write: false)
        let children = try FileManager.default.contentsOfDirectory(at: path, includingPropertiesForKeys: [.isDirectoryKey], options: []).filter { !isProtected($0) }.prefix(200).map { entry($0, config) }
        var result: [String: Any] = ["ok": true, "path": display(path, config), "name": path.lastPathComponent, "entries": children]
        if args["includeGitStatus"] as? Bool != false { result["gitStatus"] = ProcessRunner.run("/usr/bin/git", ["status", "--short", "--branch"], cwd: path, timeout: 10).output }
        return result
    }

    private func writeFile(_ args: [String: Any], _ config: MCPConfiguration, clientId: String?) throws -> [String: Any] {
        guard let input = args["path"] as? String, let content = args["content"] as? String else { throw MCPToolError("path and content are required") }
        let path = try resolve(input, config, write: true)
        try enforce(subject: "mcp_tool:write_file", action: "write", resource: path.path, clientId: clientId)
        let before = (try? Data(contentsOf: path)) ?? Data()
        let beforeHash = sha256(before)
        if let expected = args["expectedSha256"] as? String, !expected.isEmpty, expected != beforeHash { throw MCPToolError("File changed: expected SHA-256 does not match") }
        let after = Data(content.utf8)
        if args["dryRun"] as? Bool == true { return ["ok": true, "dryRun": true, "path": display(path, config), "beforeSha256": beforeHash, "afterSha256": sha256(after), "bytes": after.count] }
        if args["createDirs"] as? Bool != false { try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true) }
        var backupPath: String?
        if args["backup"] as? Bool == true, !before.isEmpty {
            let backup = path.appendingPathExtension("macmcp-backup-\(Int(Date().timeIntervalSince1970))")
            try before.write(to: backup, options: .atomic); backupPath = display(backup, config)
        }
        try content.write(to: path, atomically: true, encoding: .utf8)
        services.audit.record(clientId: clientId, subject: "mcp_tool:write_file", action: "write", resource: path.path, decision: "allow", detail: ["beforeSha256": beforeHash, "afterSha256": sha256(after), "bytes": after.count])
        var result: [String: Any] = ["ok": true, "path": display(path, config), "bytes": content.utf8.count, "sha256": sha256(after)]
        if let backupPath { result["backupPath"] = backupPath }
        return result
    }

    private func replaceInFile(_ args: [String: Any], _ config: MCPConfiguration, clientId: String?) throws -> [String: Any] {
        guard let input = args["path"] as? String, let old = args["oldText"] as? String, !old.isEmpty, let new = args["newText"] as? String else { throw MCPToolError("path, oldText and newText are required") }
        let path = try resolve(input, config, write: true)
        try enforce(subject: "mcp_tool:replace_in_file", action: "write", resource: path.path, clientId: clientId)
        let before = try String(contentsOf: path, encoding: .utf8)
        let beforeHash = sha256(Data(before.utf8))
        if let expected = args["expectedSha256"] as? String, !expected.isEmpty, expected != beforeHash { throw MCPToolError("File changed: expected SHA-256 does not match") }
        let count = before.components(separatedBy: old).count - 1
        guard count > 0 else { throw MCPToolError("oldText was not found") }
        let after: String
        if args["replaceAll"] as? Bool == true {
            after = before.replacingOccurrences(of: old, with: new)
        } else if let range = before.range(of: old) {
            after = before.replacingCharacters(in: range, with: new)
        } else { after = before }
        if args["dryRun"] as? Bool == true { return ["ok": true, "dryRun": true, "path": display(path, config), "replacements": args["replaceAll"] as? Bool == true ? count : 1, "beforeSha256": beforeHash, "afterSha256": sha256(Data(after.utf8))] }
        var backupPath: String?
        if args["backup"] as? Bool == true {
            let backup = path.appendingPathExtension("macmcp-backup-\(Int(Date().timeIntervalSince1970))")
            try before.write(to: backup, atomically: true, encoding: .utf8); backupPath = display(backup, config)
        }
        try after.write(to: path, atomically: true, encoding: .utf8)
        services.audit.record(clientId: clientId, subject: "mcp_tool:replace_in_file", action: "write", resource: path.path, decision: "allow", detail: ["replacements": count, "beforeSha256": beforeHash, "afterSha256": sha256(Data(after.utf8))])
        var result: [String: Any] = ["ok": true, "path": display(path, config), "replacements": args["replaceAll"] as? Bool == true ? count : 1, "sha256": sha256(Data(after.utf8))]
        if let backupPath { result["backupPath"] = backupPath }
        return result
    }

    private func applyPatch(_ args: [String: Any], _ config: MCPConfiguration, clientId: String?) throws -> [String: Any] {
        guard let patch = args["patch"] as? String, !patch.isEmpty else { throw MCPToolError("patch is required") }
        try enforce(subject: "mcp_tool:apply_patch", action: "write", resource: config.workspace.path, clientId: clientId)
        for line in patch.split(whereSeparator: \.isNewline) where line.hasPrefix("+++ ") || line.hasPrefix("--- ") {
            let raw = line.dropFirst(4).replacingOccurrences(of: "a/", with: "").replacingOccurrences(of: "b/", with: "")
            if raw != "/dev/null" { _ = try resolve(raw, config, write: true) }
        }
        let result = ProcessRunner.run("/usr/bin/git", ["apply", "--whitespace=nowarn", "-"], cwd: config.workspace, input: patch.data(using: .utf8), timeout: 30)
        services.audit.record(clientId: clientId, subject: "mcp_tool:apply_patch", action: "write", resource: config.workspace.path, decision: result.status == 0 ? "allow" : "failed", detail: ["bytes": patch.utf8.count])
        return ["ok": result.status == 0, "stdout": result.output, "exitCode": result.status]
    }

    private func runCommand(_ args: [String: Any], _ config: MCPConfiguration, clientId: String?) throws -> [String: Any] {
        guard let command = args["command"] as? String, !command.isEmpty else { throw MCPToolError("command is required") }
        if !config.disableCommandBlocklist {
            let lowered = command.lowercased()
            let blocked = ["rm -rf /", "mkfs", "diskutil erasedisk", "dd if=", "shutdown -h", "reboot"]
            if blocked.contains(where: lowered.contains) { throw MCPToolError("Command matches the dangerous command blocklist") }
        }
        try enforce(subject: "mcp_tool:run_command", action: "exec", resource: command, clientId: clientId)
        let cwd = try resolve(args["cwd"] as? String ?? ".", config, write: false, protected: false, forceInside: config.restrictCommands)
        let timeout = Double(min(max(args["timeoutMs"] as? Int ?? 30_000, 1000), 300_000)) / 1000
        let result = ProcessRunner.run("/bin/bash", ["-c", command], cwd: cwd, timeout: timeout)
        services.audit.record(clientId: clientId, subject: "mcp_tool:run_command", action: "exec", resource: services.audit.redact(command), decision: result.status == 0 ? "allow" : "failed", detail: ["exitCode": result.status])
        return ["ok": result.status == 0, "cwd": display(cwd, config), "command": command, "stdout": result.output, "exitCode": result.status]
    }

    private func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func resolve(_ input: String, _ config: MCPConfiguration, write: Bool, protected checkProtection: Bool = true, forceInside: Bool? = nil) throws -> URL {
        let expanded = NSString(string: input).expandingTildeInPath
        let candidate = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : config.workspace.appendingPathComponent(expanded)
        let result = candidate.standardizedFileURL
        let allowOutside = forceInside.map { !$0 } ?? (write ? config.allowOutsideWrite : config.allowOutsideRead)
        if !allowOutside && result.path != config.workspace.path && !result.path.hasPrefix(config.workspace.path + "/") { throw MCPToolError("Path escapes workspace: \(input)") }
        if checkProtection && isProtected(result) { throw MCPToolError("Path is protected: \(input)") }
        return result
    }

    private func isProtected(_ url: URL) -> Bool {
        let lower = url.standardizedFileURL.path.lowercased()
        let name = url.lastPathComponent.lowercased()
        let protectedNames = Set([".env", ".env.example", "cloud_server_key", "id_rsa", "id_ed25519", "cookies", "login data", "local state"])
        let protectedExtensions = Set(["pem", "key", "pfx", "p12", "kdbx"])
        return protectedNames.contains(name) || protectedExtensions.contains(url.pathExtension.lowercased()) || lower.contains("/.git/") || lower.hasSuffix("/.git") || lower.contains("/.ssh/")
    }

    private func skipDirectory(_ name: String) -> Bool {
        Set([".git", ".hg", ".svn", ".ssh", "node_modules", "target", "dist", "build", "coverage", ".next", ".cache"]).contains(name.lowercased())
    }

    private func entry(_ url: URL, _ config: MCPConfiguration) -> [String: Any] {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
        return ["path": display(url, config), "name": url.lastPathComponent, "type": values?.isDirectory == true ? "directory" : "file", "size": values?.fileSize ?? 0, "modifiedAt": iso(values?.contentModificationDate)]
    }

    private func display(_ url: URL, _ config: MCPConfiguration) -> String {
        let path = url.standardizedFileURL.path
        if path == config.workspace.path { return "." }
        if path.hasPrefix(config.workspace.path + "/") { return String(path.dropFirst(config.workspace.path.count + 1)) }
        return path
    }

    private func iso(_ date: Date?) -> String { date.map { ISO8601DateFormatter().string(from: $0) } ?? "" }

    private func machineArchitecture() -> String {
        var system = utsname(); uname(&system)
        return withUnsafePointer(to: &system.machine) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }

    private func rpcResult(id: Any, result: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": result] }
    private func rpcError(id: Any, code: Int, message: String) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]] }

    private func send(status: Int, json: [String: Any], on connection: NWConnection) {
        send(status: status, json: json, headers: [:], on: connection)
    }

    private func sendConnectorIcon(on connection: NWConnection) {
        guard let url = Bundle.main.url(forResource: "app-icon", withExtension: "png"),
              let data = try? Data(contentsOf: url) else {
            send(status: 404, json: ["error": "Icon not found"], on: connection)
            return
        }
        send(status: 200, contentType: "image/png", body: data, headers: ["Cache-Control": "public, max-age=3600"], on: connection)
    }

    private func send(status: Int, json: [String: Any], headers: [String: String], on connection: NWConnection) {
        let data = (try? JSONSerialization.data(withJSONObject: json, options: [])) ?? Data("{}".utf8)
        send(status: status, contentType: "application/json", body: data, headers: headers, on: connection)
    }

    private func sendEmpty(status: Int, on connection: NWConnection) { send(status: status, contentType: "text/plain", body: Data(), on: connection) }

    private func send(status: Int, contentType: String, body: Data, on connection: NWConnection) {
        send(status: status, contentType: contentType, body: body, headers: [:], on: connection)
    }

    private func send(status: Int, contentType: String, body: Data, headers: [String: String], on connection: NWConnection) {
        let reason = [200: "OK", 202: "Accepted", 400: "Bad Request", 404: "Not Found", 405: "Method Not Allowed"][status] ?? "Error"
        let extra = headers.map { "\($0.key): \($0.value)\r\n" }.joined()
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nAccess-Control-Allow-Origin: *\r\n\(extra)Connection: close\r\n\r\n"
        var response = Data(header.utf8); response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func log(_ message: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n"
        if !FileManager.default.fileExists(atPath: logURL.path) { FileManager.default.createFile(atPath: logURL.path, contents: nil) }
        if let handle = try? FileHandle(forWritingTo: logURL) { _ = try? handle.seekToEnd(); try? handle.write(contentsOf: Data(line.utf8)); try? handle.close() }
    }
}

private struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    static func parse(_ data: Data) -> HTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: separator), let header = String(data: data[..<headerRange.lowerBound], encoding: .utf8) else { return nil }
        let lines = header.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ") ?? []
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if let existing = headers[key] { headers[key] = existing + ", " + value }
            else { headers[key] = value }
        }
        let contentLength = Int(headers["content-length"] ?? "") ?? 0
        let bodyStart = headerRange.upperBound
        guard data.count >= bodyStart + contentLength else { return nil }
        return HTTPRequest(method: String(requestLine[0]), path: String(requestLine[1]).split(separator: "?").first.map(String.init) ?? "/", headers: headers, body: data.subdata(in: bodyStart..<(bodyStart + contentLength)))
    }
}

struct MCPToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum ProcessRunner {
    static func findExecutable(_ name: String) -> String? {
        let known = ["/usr/bin/\(name)", "/bin/\(name)", "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", NSString(string: "~/.local/bin/\(name)").expandingTildeInPath]
        return known.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    static func run(_ executable: String, _ arguments: [String], cwd: URL? = nil, input: Data? = nil, timeout: TimeInterval = 20) -> (status: Int32, output: String) {
        let process = Process(); let inputPipe = Pipe()
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("macmcp-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: temporary.path, contents: nil)
        guard let outputHandle = try? FileHandle(forWritingTo: temporary) else { return (-1, "Unable to create process output") }
        defer { try? outputHandle.close(); try? FileManager.default.removeItem(at: temporary) }
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments; process.currentDirectoryURL = cwd
        process.standardOutput = outputHandle; process.standardError = outputHandle
        if input != nil { process.standardInput = inputPipe }
        do {
            let finished = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in finished.signal() }
            try process.run()
            if let input { inputPipe.fileHandleForWriting.write(input); try? inputPipe.fileHandleForWriting.close() }
            if finished.wait(timeout: .now() + timeout) == .timedOut {
                process.terminate()
                if finished.wait(timeout: .now() + 0.5) == .timedOut {
                    kill(process.processIdentifier, SIGKILL)
                    _ = finished.wait(timeout: .now() + 1)
                }
            }
            try? outputHandle.synchronize()
            let data = (try? Data(contentsOf: temporary)) ?? Data()
            return (process.terminationStatus, String(data: data.prefix(2_000_000), encoding: .utf8) ?? "")
        } catch { return (-1, error.localizedDescription) }
    }
}
