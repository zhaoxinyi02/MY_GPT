import AppKit
import Foundation

struct ServiceState: Equatable {
    enum Level { case checking, healthy, warning, failed }
    var level: Level = .checking
    var detail: String = "正在检查"
}

struct FeatureOption: Identifiable {
    let id: String
    let title: String
    let detail: String
    let risk: Bool
}

struct RuntimeCheck: Identifiable {
    let id: String
    let title: String
    let detail: String
    let active: Bool
    let enforced: Bool
}

@MainActor
final class RuntimeManager: ObservableObject {
    static let featureOptions = [
        FeatureOption(id: "ENABLE_MCP", title: "启用 MCP 服务", detail: "允许 ChatGPT 与 Claude 连接这台 Mac", risk: false),
        FeatureOption(id: "ENABLE_MCP_WRITE_TOOLS", title: "允许写入文件", detail: "开放创建、替换和补丁写入工具", risk: true),
        FeatureOption(id: "ENABLE_MCP_COMMAND_TOOLS", title: "允许运行命令", detail: "开放 macOS Shell 命令执行工具", risk: true),
        FeatureOption(id: "ALLOW_OUTSIDE_WORKSPACE_READ", title: "读取工作区外文件", detail: "允许访问所选工作区之外的路径", risk: true),
        FeatureOption(id: "ALLOW_OUTSIDE_WORKSPACE_WRITE", title: "写入工作区外文件", detail: "允许修改所选工作区之外的路径", risk: true),
        FeatureOption(id: "COMMAND_RESTRICT_TO_WORKSPACE", title: "命令限制在工作区", detail: "命令只能以工作区作为执行目录", risk: false),
    ]

    @Published var local = ServiceState()
    @Published var publicEndpoint = ServiceState()
    @Published var tunnel = ServiceState()
    @Published var mcp = ServiceState()
    @Published var features: [String: Bool] = [:]
    @Published var tunnelConfig: [String: String] = [:]
    @Published var logText = "正在读取日志..."
    @Published var lastRefresh = Date()
    @Published var notice: String?
    @Published var permissionLevel = "workspace"
    @Published var runtimeChecks: [RuntimeCheck] = []
    @Published var recentJobs: [[String: Any]] = []
    @Published var recentAudit: [[String: Any]] = []
    @Published var publicBaseURL = ""

    let runtimeRoot: URL
    private var timer: Timer?
    private var publicFailureCount = 0
    private var mcpFailureCount = 0
    private var lastTunnelRecovery = Date.distantPast
    private lazy var nativeServer = NativeMCPServer(root: runtimeRoot) { [runtimeRoot] in
        MCPConfiguration.load(root: runtimeRoot)
    }

    var mcpURL: String {
        let secret = EnvironmentFile.read(at: runtimeRoot.appendingPathComponent(".env"))["MCP_PATH_SECRET"] ?? ""
        guard !normalizedPublicBaseURL.isEmpty else { return "尚未配置公网 HTTPS 地址" }
        return secret.isEmpty ? "尚未配置 MCP 密钥" : "\(normalizedPublicBaseURL)/mcp/\(secret)"
    }

    var displayMCPURL: String {
        guard mcpURL.hasPrefix("https://") else { return mcpURL }
        return "\(normalizedPublicBaseURL)/mcp/<private-secret>"
    }

    private var normalizedPublicBaseURL: String {
        publicBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private var tunnelIsConfigured: Bool {
        let address = tunnelConfig["serverAddr"] ?? ""
        let token = tunnelConfig["auth.token"] ?? ""
        return !address.isEmpty && address != "203.0.113.10" && !token.isEmpty && !token.hasPrefix("replace-")
    }

    var isHealthy: Bool {
        local.level == .healthy && publicEndpoint.level == .healthy && tunnel.level == .healthy && mcp.level == .healthy
    }

    var overallStatusTitle: String { isHealthy ? "MCP 服务运行正常" : "MCP 服务需要检查" }

    init() {
        runtimeRoot = Self.bootstrapRuntime()
        reloadSettings()
        try? nativeServer.start()
        startServicesIfNeeded()
        Task { await refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: 12, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.refresh() }
        }
    }

    deinit { timer?.invalidate() }

    func reloadSettings() {
        let env = EnvironmentFile.read(at: runtimeRoot.appendingPathComponent(".env"))
        features = Dictionary(uniqueKeysWithValues: Self.featureOptions.map { option in
            (option.id, Self.boolValue(env[option.id]))
        })
        tunnelConfig = TOMLFile.read(at: runtimeRoot.appendingPathComponent("config/frpc.toml"))
        permissionLevel = env["PERMISSION_LEVEL"] ?? "workspace"
        publicBaseURL = env["PUBLIC_BASE_URL"] ?? ""
    }

    func refresh() async {
        local = ServiceState(level: .checking, detail: "正在检查")
        publicEndpoint = ServiceState(level: .checking, detail: "正在检查")
        tunnel = ServiceState(level: .checking, detail: "正在检查")
        mcp = ServiceState(level: .checking, detail: "正在检查")

        async let localResult = Self.fetchJSON("http://127.0.0.1:8765/health")
        async let publicResult = Self.fetchJSON("\(normalizedPublicBaseURL)/health")
        let (localJSON, publicJSON) = await (localResult, publicResult)

        if case let .success(json) = localJSON {
            local = ServiceState(level: .healthy, detail: "运行中 · v\(json["version"] as? String ?? "-")")
        } else {
            local = ServiceState(level: .failed, detail: "本地端口 8765 不可达")
            nativeServer.stop()
            try? nativeServer.start()
        }

        let publicHealthy: Bool
        if case let .success(json) = publicJSON {
            publicFailureCount = 0
            publicHealthy = true
            publicEndpoint = ServiceState(level: .healthy, detail: "HTTPS 正常 · v\(json["version"] as? String ?? "-")")
        } else {
            publicFailureCount += 1
            publicHealthy = false
            publicEndpoint = ServiceState(
                level: publicFailureCount >= 3 ? .failed : .warning,
                detail: publicFailureCount >= 3 ? "公网连续检查失败" : "网络波动 · 正在自动重试"
            )
        }

        let frpcRunning = Self.runAndCapture("/usr/bin/pgrep", ["-x", "frpc"]).status == 0
        if !tunnelIsConfigured {
            tunnel = ServiceState(level: .warning, detail: "请配置公网服务器")
            mcp = ServiceState(level: .warning, detail: "等待公网隧道配置")
            lastRefresh = Date()
            loadLogs()
            refreshCoreData()
            return
        }
        tunnel = ServiceState(
            level: frpcRunning && publicHealthy ? .healthy : .warning,
            detail: frpcRunning ? (publicHealthy ? "frpc 已连接" : "frpc 正在重连") : "frpc 未运行"
        )
        if !frpcRunning {
            Self.launch(runtimeRoot.appendingPathComponent("bin/frp/frpc").path, ["-c", runtimeRoot.appendingPathComponent("config/frpc.toml").path], cwd: runtimeRoot, log: runtimeRoot.appendingPathComponent("tmp/frpc.log"))
        } else if publicFailureCount >= 3, Date().timeIntervalSince(lastTunnelRecovery) >= 60 {
            lastTunnelRecovery = Date()
            let root = runtimeRoot
            Task.detached {
                _ = Self.runAndCapture("/usr/bin/pkill", ["-x", "frpc"])
                try? await Task.sleep(for: .milliseconds(500))
                Self.launch(root.appendingPathComponent("bin/frp/frpc").path, ["-c", root.appendingPathComponent("config/frpc.toml").path], cwd: root, log: root.appendingPathComponent("tmp/frpc.log"))
            }
        }

        switch await Self.fetchMCPReachability(mcpURL) {
        case .success:
            mcpFailureCount = 0
            mcp = ServiceState(level: .healthy, detail: "可连接 · Streamable HTTP")
        case .failure:
            mcpFailureCount += 1
            mcp = ServiceState(
                level: mcpFailureCount >= 3 ? .failed : .warning,
                detail: mcpFailureCount >= 3 ? "MCP 连续检查失败" : "连接波动 · 正在自动重试"
            )
        }
        lastRefresh = Date()
        loadLogs()
        refreshCoreData()
    }

    func savePermissionLevel() {
        let allowed = ["safe", "workspace", "trusted", "unrestricted"]
        guard allowed.contains(permissionLevel) else { permissionLevel = "workspace"; return }
        var values = ["PERMISSION_LEVEL": permissionLevel]
        if permissionLevel == "unrestricted" {
            values["UNRESTRICTED_EXPIRES_AT"] = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        } else {
            values["UNRESTRICTED_EXPIRES_AT"] = ""
        }
        do {
            try EnvironmentFile.update(at: runtimeRoot.appendingPathComponent(".env"), values: values)
            notice = permissionLevel == "unrestricted" ? "无限制档将在 1 小时后自动回退到工作区档" : "安全档位已保存"
            restartLocal()
        } catch { notice = "保存失败：\(error.localizedDescription)" }
    }

    func refreshCoreData() {
        let diagnostics = nativeServer.runtimeDiagnostics()
        let enforcement = diagnostics["agentEnforcement"] as? [String: Any] ?? [:]
        runtimeChecks = [
            RuntimeCheck(id: "sqlite", title: "状态与迁移", detail: "SQLite · schema v\(diagnostics["schemaVersion"] as? Int ?? 0) · 文件权限 0600", active: true, enforced: true),
            RuntimeCheck(id: "keychain", title: "Secret Manager", detail: "凭据只保存在 macOS Keychain", active: true, enforced: true),
            RuntimeCheck(id: "worktree", title: "Agent 文件隔离", detail: "临时 Git worktree + Codex workspace-write sandbox", active: enforcement["gitWorktreeIsolation"] as? Bool == true, enforced: true),
            RuntimeCheck(id: "account", title: "独立低权限账户", detail: enforcement["dedicatedAccount"] as? Bool == true ? "_macmcp_agent 已配置" : "未配置，不会标记为已强制", active: enforcement["dedicatedAccount"] as? Bool == true, enforced: enforcement["dedicatedAccount"] as? Bool == true),
            RuntimeCheck(id: "pf", title: "UID 出网防火墙", detail: enforcement["pfUIDRules"] as? Bool == true ? "pf UID 规则已启用" : "未配置；Agent 依赖提供方原生网络沙盒", active: enforcement["pfUIDRules"] as? Bool == true, enforced: enforcement["pfUIDRules"] as? Bool == true),
            RuntimeCheck(id: "root", title: "Root Shell", detail: "Runtime 不提供通用 root shell", active: true, enforced: true)
        ]
        recentJobs = nativeServer.recentJobs()
        recentAudit = nativeServer.recentAudit()
    }

    func clearAudit() {
        nativeServer.clearAudit(); refreshCoreData(); notice = "审计记录已清空"
    }

    func saveFeatures(restart: Bool) {
        let values = Dictionary(uniqueKeysWithValues: features.map { ($0.key, $0.value ? "true" : "false") })
        do {
            try EnvironmentFile.update(at: runtimeRoot.appendingPathComponent(".env"), values: values)
            notice = restart ? "权限已保存，本地服务正在重启" : "权限设置已保存"
            if restart { restartLocal() }
        } catch {
            notice = "保存失败：\(error.localizedDescription)"
        }
    }

    func saveTunnelConfig(restart: Bool) {
        guard normalizedPublicBaseURL.hasPrefix("https://"), URL(string: normalizedPublicBaseURL)?.host != nil else {
            notice = "请填写有效的 HTTPS 公网地址"
            return
        }
        var values = tunnelConfig
        values["localIP"] = "127.0.0.1"
        values["name"] = "mac-mcp"
        values["type"] = "tcp"
        do {
            try TOMLFile.update(at: runtimeRoot.appendingPathComponent("config/frpc.toml"), values: values)
            try EnvironmentFile.update(at: runtimeRoot.appendingPathComponent(".env"), values: ["PUBLIC_BASE_URL": normalizedPublicBaseURL])
            notice = restart ? "隧道配置已保存，frpc 正在重启" : "隧道配置已保存"
            if restart { restartTunnel() }
        } catch {
            notice = "保存失败：\(error.localizedDescription)"
        }
    }

    func copyMCPURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(mcpURL, forType: .string)
        notice = "MCP 地址已复制"
    }

    func rotateSecret() {
        let secret = Self.generatePrivateSecret()
        do {
            try EnvironmentFile.update(at: runtimeRoot.appendingPathComponent(".env"), values: ["MCP_PATH_SECRET": secret])
            notice = "MCP 地址已更新，请同步修改 ChatGPT 与 Claude"
            restartLocal()
        } catch {
            notice = "更新失败：\(error.localizedDescription)"
        }
    }

    func startServicesIfNeeded() {
        try? nativeServer.start()
        Task.detached { [runtimeRoot] in
            let tunnel = TOMLFile.read(at: runtimeRoot.appendingPathComponent("config/frpc.toml"))
            let address = tunnel["serverAddr"] ?? ""
            let token = tunnel["auth.token"] ?? ""
            let configured = !address.isEmpty && address != "203.0.113.10" && !token.isEmpty && !token.hasPrefix("replace-")
            if configured && Self.runAndCapture("/usr/bin/pgrep", ["-x", "frpc"]).status != 0 {
                Self.launch(runtimeRoot.appendingPathComponent("bin/frp/frpc").path, ["-c", runtimeRoot.appendingPathComponent("config/frpc.toml").path], cwd: runtimeRoot, log: runtimeRoot.appendingPathComponent("tmp/frpc.log"))
            }
        }
    }

    func restartLocal() {
        nativeServer.stop()
        do {
            try nativeServer.start()
            notice = "原生 MCP 服务已重启"
        } catch {
            notice = "MCP 服务重启失败：\(error.localizedDescription)"
        }
        Task { try? await Task.sleep(for: .seconds(1)); await refresh() }
    }

    func restartTunnel() {
        Task.detached { [runtimeRoot] in
            _ = Self.runAndCapture("/usr/bin/pkill", ["-x", "frpc"])
            Self.launch(runtimeRoot.appendingPathComponent("bin/frp/frpc").path, ["-c", runtimeRoot.appendingPathComponent("config/frpc.toml").path], cwd: runtimeRoot, log: runtimeRoot.appendingPathComponent("tmp/frpc.log"))
            try? await Task.sleep(for: .seconds(2))
            await self.refresh()
        }
    }

    func installAutostart() {
        guard let executable = Bundle.main.executablePath else { notice = "无法定位应用程序"; return }
        let plist = Self.autostartPlistURL()
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>Label</key><string>com.lansuan.macmcp</string>
          <key>ProgramArguments</key><array><string>\(executable)</string></array>
          <key>RunAtLoad</key><true/>
          <key>ProcessType</key><string>Interactive</string>
          <key>LimitLoadToSessionType</key><string>Aqua</string>
          <key>StandardOutPath</key><string>\(runtimeRoot.appendingPathComponent("tmp/app.log").path)</string>
          <key>StandardErrorPath</key><string>\(runtimeRoot.appendingPathComponent("tmp/app.log").path)</string>
        </dict></plist>
        """
        do {
            try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            try xml.write(to: plist, atomically: true, encoding: .utf8)
            let domain = "gui/\(getuid())"
            _ = Self.runAndCapture("/bin/launchctl", ["bootout", domain, plist.path])
            let result = Self.runAndCapture("/bin/launchctl", ["bootstrap", domain, plist.path])
            notice = result.status == 0 ? "已安装登录自启动" : "安装失败：\(result.output)"
        } catch { notice = "安装失败：\(error.localizedDescription)" }
    }

    func uninstallAutostart() {
        let plist = Self.autostartPlistURL()
        _ = Self.runAndCapture("/bin/launchctl", ["bootout", "gui/\(getuid())", plist.path])
        try? FileManager.default.removeItem(at: plist)
        notice = "已卸载登录自启动"
    }

    func openRuntimeFolder() { NSWorkspace.shared.open(runtimeRoot) }

    func loadLogs() {
        let logDirectory = runtimeRoot.appendingPathComponent("tmp")
        let files = ((try? FileManager.default.contentsOfDirectory(at: logDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "log" }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return l > r
            }
            .prefix(6)
        logText = files.map { url in
            let data = (try? Data(contentsOf: url)) ?? Data()
            let tail = data.suffix(7000)
            return "── \(url.lastPathComponent) ──\n" + (String(data: tail, encoding: .utf8) ?? "无法读取日志")
        }.joined(separator: "\n\n")
        if logText.isEmpty { logText = "暂时没有运行日志。" }
    }

    private static func boolValue(_ value: String?) -> Bool {
        ["1", "true", "yes", "on"].contains((value ?? "").lowercased())
    }

    private static func bootstrapRuntime() -> URL {
        let manager = FileManager.default
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MYGPTControlPanel/runtime", isDirectory: true)
        try? manager.createDirectory(at: support, withIntermediateDirectories: true)
        try? manager.createDirectory(at: support.appendingPathComponent("tmp"), withIntermediateDirectories: true)

        guard let bundled = Bundle.main.resourceURL?.appendingPathComponent("runtime"), manager.fileExists(atPath: bundled.path) else {
            return support
        }
        for name in ["bin/frp"] {
            let source = bundled.appendingPathComponent(name)
            let target = support.appendingPathComponent(name)
            guard manager.fileExists(atPath: source.path) else { continue }
            try? manager.removeItem(at: target)
            try? manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? manager.copyItem(at: source, to: target)
        }
        for name in [".env", ".env.example", "config/frpc.toml"] {
            let source = bundled.appendingPathComponent(name)
            let target = support.appendingPathComponent(name)
            if !manager.fileExists(atPath: target.path) {
                try? manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? manager.copyItem(at: source, to: target)
            }
        }
        let envURL = support.appendingPathComponent(".env")
        let installedEnvironment = EnvironmentFile.read(at: envURL)
        var environmentUpdates: [String: String] = [:]
        let installedSecret = installedEnvironment["MCP_PATH_SECRET"] ?? ""
        if installedSecret.isEmpty || installedSecret.hasPrefix("replace-") {
            environmentUpdates["MCP_PATH_SECRET"] = generatePrivateSecret()
        }
        let workspace = installedEnvironment["WORKSPACE_ROOT"] ?? ""
        if workspace.isEmpty || workspace == "/Users/yourname" {
            environmentUpdates["WORKSPACE_ROOT"] = NSHomeDirectory()
        }
        if !environmentUpdates.isEmpty {
            try? EnvironmentFile.update(at: envURL, values: environmentUpdates)
        }
        try? TOMLFile.update(at: support.appendingPathComponent("config/frpc.toml"), values: ["name": "mac-mcp"])
        try? TOMLFile.ensureResilientTransport(at: support.appendingPathComponent("config/frpc.toml"))
        for executable in ["bin/frp/frpc"] {
            try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: support.appendingPathComponent(executable).path)
        }
        return support
    }

    nonisolated private static func generatePrivateSecret() -> String {
        let bytes = (0..<30).map { _ in UInt8.random(in: 0...255) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    nonisolated private static func autostartPlistURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/com.lansuan.macmcp.plist")
    }

    nonisolated private static func fetchJSON(_ urlString: String) async -> Result<[String: Any], Error> {
        guard let url = URL(string: urlString) else { return .failure(URLError(.badURL)) }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 8
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else { throw URLError(.badServerResponse) }
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            return .success(json)
        } catch { return .failure(error) }
    }

    nonisolated private static func fetchMCPReachability(_ urlString: String) async -> Result<Void, Error> {
        guard let url = URL(string: urlString) else { return .failure(URLError(.badURL)) }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 8
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 405 || 200..<300 ~= http.statusCode else {
                throw URLError(.badServerResponse)
            }
            return .success(())
        } catch { return .failure(error) }
    }

    nonisolated private static func launch(_ executable: String, _ arguments: [String], cwd: URL, log: URL) {
        FileManager.default.createFile(atPath: log.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: log) else { return }
        _ = try? handle.seekToEnd()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = cwd
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        try? process.run()
    }

    nonisolated private static func runAndCapture(_ executable: String, _ arguments: [String], cwd: URL? = nil) -> (status: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = cwd
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch { return (-1, error.localizedDescription) }
    }
}

enum EnvironmentFile {
    static func read(at url: URL) -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        return Dictionary(uniqueKeysWithValues: text.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = String(raw)
            guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("#"), let index = line.firstIndex(of: "=") else { return nil }
            return (String(line[..<index]).trimmingCharacters(in: .whitespaces), String(line[line.index(after: index)...]).trimmingCharacters(in: .whitespaces))
        })
    }

    static func update(at url: URL, values: [String: String]) throws {
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: .newlines)
        var pending = values
        for index in lines.indices {
            guard let separator = lines[index].firstIndex(of: "=") else { continue }
            let key = String(lines[index][..<separator]).trimmingCharacters(in: .whitespaces)
            if let value = pending.removeValue(forKey: key) { lines[index] = "\(key)=\(value)" }
        }
        lines.append(contentsOf: pending.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" })
        try (lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

enum TOMLFile {
    static func read(at url: URL) -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        return Dictionary(uniqueKeysWithValues: text.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), !line.hasPrefix("["), let separator = line.firstIndex(of: "=") else { return nil }
            let key = String(line[..<separator]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: separator)...]).trimmingCharacters(in: CharacterSet(charactersIn: " \""))
            return (key, value)
        })
    }

    static func update(at url: URL, values: [String: String]) throws {
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: .newlines)
        var pending = values
        let quoted = Set(["serverAddr", "auth.method", "auth.token", "name", "type", "localIP", "transport.protocol"])
        for index in lines.indices {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let separator = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<separator]).trimmingCharacters(in: .whitespaces)
            if let value = pending.removeValue(forKey: key) { lines[index] = quoted.contains(key) ? "\(key) = \"\(value)\"" : "\(key) = \(value)" }
        }
        lines.append(contentsOf: pending.sorted(by: { $0.key < $1.key }).map { quoted.contains($0.key) ? "\($0.key) = \"\($0.value)\"" : "\($0.key) = \($0.value)" })
        try (lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    static func ensureResilientTransport(at url: URL) throws {
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: .newlines)
        lines.removeAll { line in
            let key = line.trimmingCharacters(in: .whitespaces)
            return key.hasPrefix("transport.protocol") || key.hasPrefix("transport.tls.enable")
                || key.hasPrefix("transport.heartbeatInterval") || key.hasPrefix("transport.heartbeatTimeout")
                || key.hasPrefix("transport.tcpMuxKeepaliveInterval") || key.hasPrefix("transport.dialServerTimeout")
        }
        let proxyIndex = lines.firstIndex { $0.trimmingCharacters(in: .whitespaces) == "[[proxies]]" } ?? lines.endIndex
        lines.insert(contentsOf: [
            "transport.protocol = \"tcp\"",
            "transport.tls.enable = true",
            "transport.dialServerTimeout = 10",
            "transport.heartbeatInterval = 15",
            "transport.heartbeatTimeout = 45",
            "transport.tcpMuxKeepaliveInterval = 15",
            ""
        ], at: proxyIndex)
        try (lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}
