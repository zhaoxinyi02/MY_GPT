import AppKit
import CSQLite
import CryptoKit
import Darwin
import Foundation
import Security
import UniformTypeIdentifiers

enum RuntimeValue {
    static func json(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    static func object(_ text: String) -> [String: Any] {
        guard let data = text.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return value
    }

    static func now() -> String { ISO8601DateFormatter().string(from: Date()) }
    static func id(_ prefix: String) -> String { "\(prefix)_\(UUID().uuidString.lowercased())" }
}

final class StateStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.lansuan.macmcp.sqlite")
    private var db: OpaquePointer?
    let url: URL

    init(root: URL) {
        let stateDirectory = root.appendingPathComponent("state", isDirectory: true)
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        url = stateDirectory.appendingPathComponent("state.sqlite")
        if sqlite3_open_v2(url.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK {
            db = nil
        }
        chmod(url.path, S_IRUSR | S_IWUSR)
        migrate()
    }

    deinit { if let db { sqlite3_close(db) } }

    func execute(_ sql: String, _ values: [String?] = []) {
        queue.sync { executeUnlocked(sql, values) }
    }

    func query(_ sql: String, _ values: [String?] = []) -> [[String: String]] {
        queue.sync {
            guard let db else { return [] }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return [] }
            defer { sqlite3_finalize(statement) }
            bind(values, to: statement)
            var rows: [[String: String]] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                var row: [String: String] = [:]
                for index in 0..<sqlite3_column_count(statement) {
                    guard let rawName = sqlite3_column_name(statement, index) else { continue }
                    let name = String(cString: rawName)
                    if let rawValue = sqlite3_column_text(statement, index) {
                        row[name] = String(cString: rawValue)
                    } else {
                        row[name] = ""
                    }
                }
                rows.append(row)
            }
            return rows
        }
    }

    private func executeUnlocked(_ sql: String, _ values: [String?]) {
        guard let db else { return }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return }
        defer { sqlite3_finalize(statement) }
        bind(values, to: statement)
        _ = sqlite3_step(statement)
    }

    private func bind(_ values: [String?], to statement: OpaquePointer) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            if let value {
                sqlite3_bind_text(statement, Int32(offset + 1), value, -1, transient)
            } else {
                sqlite3_bind_null(statement, Int32(offset + 1))
            }
        }
    }

    private func migrate() {
        execute("PRAGMA journal_mode=WAL")
        execute("PRAGMA foreign_keys=ON")
        execute("CREATE TABLE IF NOT EXISTS schema_meta (version INTEGER NOT NULL)")
        if query("SELECT version FROM schema_meta LIMIT 1").isEmpty {
            execute("INSERT INTO schema_meta(version) VALUES('1')")
        }
        execute("CREATE TABLE IF NOT EXISTS clients (id TEXT PRIMARY KEY, name TEXT NOT NULL, version TEXT, user_agent TEXT, level TEXT NOT NULL, created_at TEXT NOT NULL, last_seen_at TEXT NOT NULL, revoked_at TEXT)")
        execute("CREATE UNIQUE INDEX IF NOT EXISTS clients_name_idx ON clients(name, user_agent)")
        execute("CREATE TABLE IF NOT EXISTS audit (id INTEGER PRIMARY KEY AUTOINCREMENT, created_at TEXT NOT NULL, client_id TEXT, subject TEXT NOT NULL, action TEXT NOT NULL, resource TEXT, decision TEXT NOT NULL, detail TEXT NOT NULL)")
        execute("CREATE INDEX IF NOT EXISTS audit_created_idx ON audit(created_at DESC)")
        execute("CREATE TABLE IF NOT EXISTS events (id TEXT PRIMARY KEY, created_at TEXT NOT NULL, client_id TEXT, type TEXT NOT NULL, payload TEXT NOT NULL, acked_at TEXT)")
        execute("CREATE INDEX IF NOT EXISTS events_client_idx ON events(client_id, acked_at, created_at)")
        execute("CREATE TABLE IF NOT EXISTS jobs (id TEXT PRIMARY KEY, kind TEXT NOT NULL, status TEXT NOT NULL, command_label TEXT NOT NULL, cwd TEXT NOT NULL, log_path TEXT NOT NULL, pid TEXT, exit_code TEXT, created_at TEXT NOT NULL, started_at TEXT, finished_at TEXT, metadata TEXT NOT NULL)")
        execute("CREATE TABLE IF NOT EXISTS secrets (name TEXT PRIMARY KEY, purpose TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL)")
    }
}

struct PolicyDecision {
    let allow: Bool
    let requireConfirm: Bool
    let reason: String
    let level: String

    var dictionary: [String: Any] {
        ["allow": allow, "requireConfirm": requireConfirm, "reason": reason, "level": level]
    }
}

final class PolicyEngine: @unchecked Sendable {
    private let configuration: @Sendable () -> MCPConfiguration

    init(configuration: @escaping @Sendable () -> MCPConfiguration) {
        self.configuration = configuration
    }

    func check(subject: String, action: String, resource: String, context: [String: Any] = [:]) -> PolicyDecision {
        let config = configuration()
        var level = config.permissionLevel
        if level == "unrestricted", let expires = config.unrestrictedExpiresAt,
           ISO8601DateFormatter().date(from: expires).map({ $0 <= Date() }) != false {
            level = "workspace"
        }
        let standardized = NSString(string: resource).expandingTildeInPath.lowercased()
        let protectedFragments = ["/.ssh/", "/library/launchdaemons/", "/system/", "/private/etc/sudoers", "/.env", "cloud_server_key"]
        if protectedFragments.contains(where: standardized.contains), subject != "privileged_helper" {
            return PolicyDecision(allow: false, requireConfirm: false, reason: "Protected system or secret path", level: level)
        }
        if action == "exec" {
            let command = resource.lowercased()
            let alwaysDenied = ["git push --force", "git push -f", "rm -rf /", "diskutil erasedisk", "mkfs", "shutdown -h", "reboot", "sudo "]
            if alwaysDenied.contains(where: command.contains) {
                return PolicyDecision(allow: false, requireConfirm: true, reason: "Always-confirm dangerous command", level: level)
            }
        }
        let workspacePath = config.workspace.standardizedFileURL.path.lowercased()
        let insideWorkspace = standardized == workspacePath || standardized.hasPrefix(workspacePath + "/") || action == "exec"
        switch level {
        case "safe":
            let allowed = ["read", "list", "metadata", "policy_check"].contains(action)
            return PolicyDecision(allow: allowed, requireConfirm: !allowed, reason: allowed ? "Read-only safe level" : "Safe level blocks mutation", level: level)
        case "trusted":
            return PolicyDecision(allow: insideWorkspace, requireConfirm: action == "git_push" || !insideWorkspace, reason: insideWorkspace ? "Trusted workspace" : "Outside workspace", level: level)
        case "unrestricted":
            return PolicyDecision(allow: true, requireConfirm: action == "git_push" || action == "privileged", reason: "Temporary unrestricted level", level: level)
        default:
            return PolicyDecision(allow: insideWorkspace, requireConfirm: action == "git_commit" || action == "git_push" || !insideWorkspace, reason: insideWorkspace ? "Workspace boundary" : "Outside workspace", level: "workspace")
        }
    }
}

final class AuditLogger: @unchecked Sendable {
    private let store: StateStore
    init(store: StateStore) { self.store = store }

    func record(clientId: String?, subject: String, action: String, resource: String?, decision: String, detail: Any = [:]) {
        let detailText = redact(RuntimeValue.json(detail))
        store.execute("INSERT INTO audit(created_at, client_id, subject, action, resource, decision, detail) VALUES(?,?,?,?,?,?,?)", [RuntimeValue.now(), clientId, subject, action, resource.map(redact), decision, detailText])
    }

    func list(limit: Int, clientId: String? = nil) -> [[String: Any]] {
        let bounded = min(max(limit, 1), 500)
        let rows: [[String: String]]
        if let clientId {
            rows = store.query("SELECT * FROM audit WHERE client_id=? ORDER BY id DESC LIMIT \(bounded)", [clientId])
        } else {
            rows = store.query("SELECT * FROM audit ORDER BY id DESC LIMIT \(bounded)")
        }
        return rows.map { $0 as [String: Any] }
    }

    func clear(before: String?) {
        if let before { store.execute("DELETE FROM audit WHERE created_at < ?", [before]) }
        else { store.execute("DELETE FROM audit") }
    }

    func redact(_ input: String) -> String {
        var value = input
        let patterns = [
            "(?i)Bearer\\s+[A-Za-z0-9._~+\\-/=]+",
            "(?i)(authorization[\\\"' :=]+)[^\\s\\\"']+",
            "(?i)(token|api[_-]?key|secret|password)([\\\"' :=]+)[^\\s,}\\\"']+",
            "(?i)(mysql[^\\n]*?-p)[^\\s]+"
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(value.startIndex..., in: value)
            value = regex.stringByReplacingMatches(in: value, range: range, withTemplate: "$1[REDACTED]")
        }
        return value
    }
}

final class EventBus: @unchecked Sendable {
    private let store: StateStore
    init(store: StateStore) { self.store = store }

    @discardableResult
    func publish(clientId: String?, type: String, payload: [String: Any]) -> String {
        let id = RuntimeValue.id("evt")
        store.execute("INSERT INTO events(id, created_at, client_id, type, payload) VALUES(?,?,?,?,?)", [id, RuntimeValue.now(), clientId, type, RuntimeValue.json(payload)])
        return id
    }

    func poll(clientId: String?, limit: Int) -> [[String: Any]] {
        let bounded = min(max(limit, 1), 100)
        let rows = store.query("SELECT * FROM events WHERE acked_at IS NULL AND (client_id IS NULL OR client_id=?) ORDER BY created_at LIMIT \(bounded)", [clientId])
        return rows.map { row in
            ["id": row["id"] ?? "", "createdAt": row["created_at"] ?? "", "type": row["type"] ?? "", "payload": RuntimeValue.object(row["payload"] ?? "{}")]
        }
    }

    func ack(ids: [String]) -> Int {
        for id in ids.prefix(100) { store.execute("UPDATE events SET acked_at=? WHERE id=? AND acked_at IS NULL", [RuntimeValue.now(), id]) }
        return ids.count
    }
}

final class ClientRegistry: @unchecked Sendable {
    private let store: StateStore
    private let lock = NSLock()
    private var sessions: [String: String] = [:]

    init(store: StateStore) { self.store = store }

    func register(name: String, version: String, userAgent: String) -> (sessionId: String, clientId: String) {
        let existing = store.query("SELECT id FROM clients WHERE name=? AND user_agent=? AND revoked_at IS NULL LIMIT 1", [name, userAgent]).first?["id"]
        let clientId = existing ?? RuntimeValue.id("client")
        if existing == nil {
            store.execute("INSERT INTO clients(id,name,version,user_agent,level,created_at,last_seen_at) VALUES(?,?,?,?,?,?,?)", [clientId, name, version, userAgent, "workspace", RuntimeValue.now(), RuntimeValue.now()])
        } else {
            store.execute("UPDATE clients SET version=?, last_seen_at=? WHERE id=?", [version, RuntimeValue.now(), clientId])
        }
        let sessionId = UUID().uuidString.lowercased()
        lock.lock(); sessions[sessionId] = clientId; lock.unlock()
        return (sessionId, clientId)
    }

    func clientId(sessionId: String?) -> String? {
        guard let sessionId else { return nil }
        lock.lock(); defer { lock.unlock() }
        return sessions[sessionId]
    }

    func list() -> [[String: Any]] { store.query("SELECT id,name,version,user_agent,level,created_at,last_seen_at,revoked_at FROM clients ORDER BY last_seen_at DESC").map { $0 as [String: Any] } }

    func revoke(_ clientId: String) {
        store.execute("UPDATE clients SET revoked_at=? WHERE id=?", [RuntimeValue.now(), clientId])
        lock.lock(); sessions = sessions.filter { $0.value != clientId }; lock.unlock()
    }
}

final class SecretStore: @unchecked Sendable {
    private let store: StateStore
    private let service = "com.lansuan.macmcp.secret"
    init(store: StateStore) { self.store = store }

    func put(name: String, value: String, purpose: String) throws {
        guard name.range(of: "^[A-Za-z][A-Za-z0-9_.-]{1,63}$", options: .regularExpression) != nil else { throw MCPToolError("Invalid secret name") }
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: name]
        let data = Data(value.utf8)
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = base; add[kSecValueData as String] = data
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw MCPToolError("Unable to store secret in Keychain") }
        } else if status != errSecSuccess { throw MCPToolError("Unable to update Keychain secret") }
        let now = RuntimeValue.now()
        store.execute("INSERT INTO secrets(name,purpose,created_at,updated_at) VALUES(?,?,?,?) ON CONFLICT(name) DO UPDATE SET purpose=excluded.purpose, updated_at=excluded.updated_at", [name, purpose, now, now])
    }

    func get(_ name: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func list() -> [[String: Any]] { store.query("SELECT name,purpose,created_at,updated_at FROM secrets ORDER BY name").map { $0 as [String: Any] } }

    func delete(_ name: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: name]
        SecItemDelete(query as CFDictionary)
        store.execute("DELETE FROM secrets WHERE name=?", [name])
    }
}

final class JobManager: @unchecked Sendable {
    private let root: URL
    private let store: StateStore
    private let events: EventBus
    private let audit: AuditLogger
    private let secrets: SecretStore
    private let lock = NSLock()
    private var running: [String: Process] = [:]
    private var inputs: [String: FileHandle] = [:]

    init(root: URL, store: StateStore, events: EventBus, audit: AuditLogger, secrets: SecretStore) {
        self.root = root.appendingPathComponent("jobs", isDirectory: true)
        self.store = store; self.events = events; self.audit = audit; self.secrets = secrets
        try? FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
    }

    func start(kind: String = "command", executable: String = "/bin/bash", arguments: [String], cwd: URL, timeout: TimeInterval, clientId: String?, label: String, secretEnvironment: [String: String] = [:], metadata: [String: Any] = [:], acceptsInput: Bool = true) throws -> [String: Any] {
        let id = RuntimeValue.id(kind == "agent" ? "agent" : "job")
        let directory = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let logURL = directory.appendingPathComponent("output.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: logURL) else { throw MCPToolError("Unable to create job log") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = cwd
        var environment = ProcessInfo.processInfo.environment
        environment["MACMCP_JOB_ID"] = id
        for (variable, secretName) in secretEnvironment {
            guard variable.range(of: "^[A-Z_][A-Z0-9_]*$", options: .regularExpression) != nil else { throw MCPToolError("Invalid environment variable: \(variable)") }
            guard let secret = secrets.get(secretName) else { throw MCPToolError("Secret not found: \(secretName)") }
            environment[variable] = secret
        }
        process.environment = environment
        process.standardOutput = handle; process.standardError = handle
        let inputPipe = acceptsInput ? Pipe() : nil
        process.standardInput = inputPipe ?? FileHandle.nullDevice
        let created = RuntimeValue.now()
        store.execute("INSERT INTO jobs(id,kind,status,command_label,cwd,log_path,created_at,metadata) VALUES(?,?,?,?,?,?,?,?)", [id, kind, "starting", label, cwd.path, logURL.path, created, RuntimeValue.json(metadata)])
        process.terminationHandler = { [weak self] process in
            try? handle.synchronize()
            try? handle.close()
            guard let self else { return }
            let status = process.terminationStatus == 0 ? "completed" : "failed"
            self.store.execute("UPDATE jobs SET status=?, exit_code=?, finished_at=? WHERE id=?", [status, String(process.terminationStatus), RuntimeValue.now(), id])
            self.lock.lock(); self.running.removeValue(forKey: id); let input = self.inputs.removeValue(forKey: id); self.lock.unlock()
            try? input?.close()
            self.events.publish(clientId: clientId, type: "job.\(status)", payload: ["jobId": id, "exitCode": process.terminationStatus])
            self.audit.record(clientId: clientId, subject: "job_manager", action: "finish", resource: id, decision: status, detail: ["exitCode": process.terminationStatus])
        }
        do {
            try process.run()
            lock.lock(); running[id] = process; if let inputPipe { inputs[id] = inputPipe.fileHandleForWriting }; lock.unlock()
            store.execute("UPDATE jobs SET status='running', pid=?, started_at=? WHERE id=?", [String(process.processIdentifier), RuntimeValue.now(), id])
            events.publish(clientId: clientId, type: "job.started", payload: ["jobId": id, "kind": kind])
            audit.record(clientId: clientId, subject: "job_manager", action: "start", resource: cwd.path, decision: "allow", detail: ["jobId": id, "label": label, "environmentVariables": Array(secretEnvironment.keys)])
            if timeout > 0 {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self, weak process] in
                    guard let self, let process, process.isRunning else { return }
                    process.terminate()
                    self.events.publish(clientId: clientId, type: "job.timeout", payload: ["jobId": id, "timeoutSeconds": timeout])
                }
            }
            return ["ok": true, "jobId": id, "status": "running", "createdAt": created]
        } catch {
            try? handle.close()
            store.execute("UPDATE jobs SET status='failed', finished_at=?, metadata=? WHERE id=?", [RuntimeValue.now(), RuntimeValue.json(["launchError": error.localizedDescription]), id])
            throw error
        }
    }

    func status(_ id: String) -> [String: Any] {
        guard let row = store.query("SELECT * FROM jobs WHERE id=? LIMIT 1", [id]).first else { return ["ok": false, "error": "Job not found"] }
        return ["ok": true, "job": row]
    }

    func list(limit: Int) -> [[String: Any]] {
        store.query("SELECT id,kind,status,command_label,cwd,pid,exit_code,created_at,started_at,finished_at,metadata FROM jobs ORDER BY created_at DESC LIMIT \(min(max(limit, 1), 200))").map { $0 as [String: Any] }
    }

    func logs(_ id: String, offset: Int, maxBytes: Int) -> [String: Any] {
        guard let row = store.query("SELECT log_path,status FROM jobs WHERE id=? LIMIT 1", [id]).first,
              let path = row["log_path"], let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return ["ok": false, "error": "Job log not found"] }
        defer { try? handle.close() }
        let safeOffset = UInt64(max(offset, 0)); try? handle.seek(toOffset: safeOffset)
        let data = (try? handle.read(upToCount: min(max(maxBytes, 1), 1_000_000))) ?? Data()
        let end = safeOffset + UInt64(data.count)
        return ["ok": true, "jobId": id, "status": row["status"] ?? "unknown", "offset": safeOffset, "nextOffset": end, "text": String(data: data, encoding: .utf8) ?? data.base64EncodedString()]
    }

    func cancel(_ id: String) -> [String: Any] {
        lock.lock(); let process = running[id]; lock.unlock()
        guard let process, process.isRunning else { return ["ok": false, "error": "Job is not running"] }
        process.terminate()
        store.execute("UPDATE jobs SET status='cancelling' WHERE id=?", [id])
        return ["ok": true, "jobId": id, "status": "cancelling"]
    }

    func input(_ id: String, text: String, appendNewline: Bool) -> [String: Any] {
        lock.lock(); let handle = inputs[id]; lock.unlock()
        guard let handle else { return ["ok": false, "error": "Job is not accepting input"] }
        let payload = text + (appendNewline ? "\n" : "")
        do { try handle.write(contentsOf: Data(payload.utf8)); return ["ok": true, "jobId": id, "bytes": payload.utf8.count] }
        catch { return ["ok": false, "error": error.localizedDescription] }
    }

    func signal(_ id: String, signal: Int32, status: String) -> [String: Any] {
        lock.lock(); let process = running[id]; lock.unlock()
        guard let process, process.isRunning else { return ["ok": false, "error": "Job is not running"] }
        let result = kill(process.processIdentifier, signal)
        if result == 0 { store.execute("UPDATE jobs SET status=? WHERE id=?", [status, id]) }
        return ["ok": result == 0, "jobId": id, "status": status]
    }

    func result(_ id: String) -> [String: Any] {
        var value = status(id)
        value["output"] = logs(id, offset: 0, maxBytes: 1_000_000)["text"] ?? ""
        return value
    }

    func artifacts(_ id: String) -> [String: Any] {
        let directory = root.appendingPathComponent(id)
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []).map { url -> [String: Any] in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return ["name": url.lastPathComponent, "path": url.path, "size": size, "uri": url.absoluteString]
        }
        return ["ok": true, "jobId": id, "artifacts": files]
    }

    func metadata(_ id: String) -> [String: Any] {
        guard let text = store.query("SELECT metadata FROM jobs WHERE id=? LIMIT 1", [id]).first?["metadata"] else { return [:] }
        return RuntimeValue.object(text)
    }
}

final class TerminalBroker: @unchecked Sendable {
    private let root: URL
    private let audit: AuditLogger
    init(root: URL, audit: AuditLogger) {
        self.root = root.appendingPathComponent("terminals", isDirectory: true); self.audit = audit
        try? FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
    }

    func create(cwd: URL, shell: String, clientId: String?) throws -> [String: Any] {
        let id = RuntimeValue.id("term")
        let directory = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let input = directory.appendingPathComponent("input.fifo")
        let output = directory.appendingPathComponent("output.log")
        let meta = directory.appendingPathComponent("meta.json")
        guard mkfifo(input.path, S_IRUSR | S_IWUSR) == 0 else { throw MCPToolError("Unable to create terminal channel") }
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let command = "cd \(Self.quote(cwd.path)) && /usr/bin/tail -f \(Self.quote(input.path)) | SHELL=\(Self.quote(shell)) /usr/bin/script -q -F \(Self.quote(output.path)) \(Self.quote(shell)) -l"
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/sh"); process.arguments = ["-c", command]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); setpgid(process.processIdentifier, process.processIdentifier)
        let metadata: [String: Any] = ["id": id, "pid": process.processIdentifier, "cwd": cwd.path, "shell": shell, "createdAt": RuntimeValue.now(), "lastActivityAt": RuntimeValue.now()]
        try RuntimeValue.json(metadata).write(to: meta, atomically: true, encoding: .utf8)
        audit.record(clientId: clientId, subject: "pty_broker", action: "create", resource: cwd.path, decision: "allow", detail: ["terminalId": id, "shell": shell])
        return ["ok": true, "terminal": metadata]
    }

    func write(_ id: String, text: String, appendNewline: Bool, clientId: String?) -> [String: Any] {
        let input = root.appendingPathComponent(id).appendingPathComponent("input.fifo")
        guard FileManager.default.fileExists(atPath: input.path), let handle = try? FileHandle(forWritingTo: input) else { return ["ok": false, "error": "Terminal not found"] }
        let payload = text + (appendNewline ? "\n" : "")
        try? handle.write(contentsOf: Data(payload.utf8)); try? handle.close()
        updateActivity(id)
        audit.record(clientId: clientId, subject: "pty_broker", action: "write", resource: id, decision: "allow", detail: ["bytes": payload.utf8.count])
        return ["ok": true, "terminalId": id, "bytes": payload.utf8.count]
    }

    func read(_ id: String, offset: Int, maxBytes: Int) -> [String: Any] {
        let output = root.appendingPathComponent(id).appendingPathComponent("output.log")
        guard let handle = try? FileHandle(forReadingFrom: output) else { return ["ok": false, "error": "Terminal not found"] }
        defer { try? handle.close() }
        let start = UInt64(max(0, offset)); try? handle.seek(toOffset: start)
        let data = (try? handle.read(upToCount: min(max(maxBytes, 1), 1_000_000))) ?? Data()
        return ["ok": true, "terminalId": id, "offset": start, "nextOffset": start + UInt64(data.count), "text": String(data: data, encoding: .utf8) ?? data.base64EncodedString()]
    }

    func list() -> [[String: Any]] {
        let directories = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return directories.compactMap { directory in
            let meta = directory.appendingPathComponent("meta.json")
            guard let text = try? String(contentsOf: meta, encoding: .utf8) else { return nil }
            var value = RuntimeValue.object(text)
            if let pid = value["pid"] as? Int { value["alive"] = kill(Int32(pid), 0) == 0 }
            return value
        }
    }

    func signal(_ id: String, signal: Int32) -> [String: Any] {
        guard let pid = metadata(id)["pid"] as? Int else { return ["ok": false, "error": "Terminal not found"] }
        let result = kill(-Int32(pid), signal)
        return ["ok": result == 0, "terminalId": id, "signal": signal]
    }

    func close(_ id: String) -> [String: Any] {
        let result = signal(id, signal: SIGTERM)
        return result.merging(["closed": result["ok"] as? Bool ?? false]) { _, new in new }
    }

    func expect(_ id: String, pattern: String, offset: Int, timeoutSeconds: Int) -> [String: Any] {
        let deadline = Date().addingTimeInterval(TimeInterval(min(max(timeoutSeconds, 1), 30)))
        while Date() < deadline {
            let result = read(id, offset: offset, maxBytes: 1_000_000)
            let text = result["text"] as? String ?? ""
            if text.range(of: pattern, options: .regularExpression) != nil {
                return ["ok": true, "terminalId": id, "matched": true, "pattern": pattern, "output": text, "nextOffset": result["nextOffset"] ?? offset]
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return ["ok": true, "terminalId": id, "matched": false, "pattern": pattern]
    }

    func resize(_ id: String, rows: Int, columns: Int, clientId: String?) -> [String: Any] {
        write(id, text: "stty rows \(min(max(rows, 10), 300)) cols \(min(max(columns, 20), 500))", appendNewline: true, clientId: clientId)
    }

    func gc(maxAgeHours: Int) -> [String: Any] {
        let cutoff = Date().addingTimeInterval(-TimeInterval(min(max(maxAgeHours, 1), 168) * 3600))
        var removed: [String] = []
        for terminal in list() {
            guard terminal["alive"] as? Bool != true,
                  let id = terminal["id"] as? String,
                  let created = terminal["createdAt"] as? String,
                  ISO8601DateFormatter().date(from: created).map({ $0 < cutoff }) == true else { continue }
            try? FileManager.default.removeItem(at: root.appendingPathComponent(id)); removed.append(id)
        }
        return ["ok": true, "removed": removed]
    }

    private func metadata(_ id: String) -> [String: Any] {
        let url = root.appendingPathComponent(id).appendingPathComponent("meta.json")
        return (try? String(contentsOf: url, encoding: .utf8)).map(RuntimeValue.object) ?? [:]
    }

    private func updateActivity(_ id: String) {
        let url = root.appendingPathComponent(id).appendingPathComponent("meta.json")
        var value = metadata(id); guard !value.isEmpty else { return }
        value["lastActivityAt"] = RuntimeValue.now()
        try? RuntimeValue.json(value).write(to: url, atomically: true, encoding: .utf8)
    }

    private static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

final class CoreServices: @unchecked Sendable {
    let store: StateStore
    let audit: AuditLogger
    let events: EventBus
    let clients: ClientRegistry
    let secrets: SecretStore
    let policy: PolicyEngine
    let jobs: JobManager
    let terminals: TerminalBroker
    let root: URL

    init(root: URL, configuration: @escaping @Sendable () -> MCPConfiguration) {
        self.root = root
        store = StateStore(root: root)
        audit = AuditLogger(store: store)
        events = EventBus(store: store)
        clients = ClientRegistry(store: store)
        secrets = SecretStore(store: store)
        policy = PolicyEngine(configuration: configuration)
        jobs = JobManager(root: root, store: store, events: events, audit: audit, secrets: secrets)
        terminals = TerminalBroker(root: root, audit: audit)
    }

    func diagnostics() -> [String: Any] {
        let codex = FileManager.default.isExecutableFile(atPath: "/Applications/ChatGPT.app/Contents/Resources/codex")
        let claude = FileManager.default.isExecutableFile(atPath: NSString(string: "~/.local/bin/claude").expandingTildeInPath)
        let dedicatedUser = ProcessRunner.run("/usr/bin/dscl", [".", "-read", "/Users/_macmcp_agent"], timeout: 3).status == 0
        return [
            "ok": true,
            "apiVersion": "3.0",
            "schemaVersion": 1,
            "stateStore": ["backend": "SQLite", "path": store.url.path, "mode": "0600"],
            "keychain": ["backend": "macOS Keychain", "available": true],
            "agentEnforcement": ["codexWorkspaceSandbox": codex, "claudeCodeAvailable": claude, "gitWorktreeIsolation": true, "dedicatedAccount": dedicatedUser, "pfUIDRules": false],
            "ptyBroker": ["backend": "independent script process", "survivesCoreRestart": true],
            "limits": ["rootShell": false, "forcePush": false]
        ]
    }
}
