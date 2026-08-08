import AppKit
import SwiftUI

enum PanelPage: String, CaseIterable, Identifiable {
    case overview = "状态总览"
    case integrations = "平台接入"
    case permissions = "功能权限"
    case security = "安全边界"
    case jobs = "任务中心"
    case audit = "审计记录"
    case tunnel = "公网隧道"
    case logs = "运行日志"
    case settings = "服务设置"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .integrations: "link"
        case .permissions: "lock.shield"
        case .security: "checkmark.shield"
        case .jobs: "terminal"
        case .audit: "list.clipboard"
        case .tunnel: "network"
        case .logs: "text.alignleft"
        case .settings: "gearshape"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var runtime: RuntimeManager
    @State private var selection: PanelPage? = .overview

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                BrandHeader()
                List(PanelPage.allCases, selection: $selection) { page in
                    Label(page.rawValue, systemImage: page.icon)
                        .font(.system(size: 13, weight: .medium))
                        .tag(page)
                        .padding(.vertical, 4)
                }
                .listStyle(.sidebar)
                Divider()
                HStack(spacing: 8) {
                    Circle().fill(runtime.isHealthy ? Color.green : Color.orange).frame(width: 8, height: 8)
                    Text(runtime.overallStatusTitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                .padding(16)
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 230, max: 250)
            .background(.thinMaterial)
        } detail: {
            Group {
                switch selection ?? .overview {
                case .overview: OverviewView()
                case .integrations: IntegrationsView()
                case .permissions: PermissionsView()
                case .security: SecurityView()
                case .jobs: JobsView()
                case .audit: AuditView()
                case .tunnel: TunnelView()
                case .logs: LogsView()
                case .settings: SettingsView()
                }
            }
            .environmentObject(runtime)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .tint(Color(red: 0.20, green: 0.45, blue: 0.78))
        .alert("Mac MCP", isPresented: Binding(get: { runtime.notice != nil }, set: { if !$0 { runtime.notice = nil } })) {
            Button("好") { runtime.notice = nil }
        } message: {
            Text(runtime.notice ?? "")
        }
    }
}

private struct BrandHeader: View {
    var body: some View {
        HStack(spacing: 11) {
            if let path = Bundle.main.path(forResource: "brand-mark", ofType: "png"), let image = NSImage(contentsOfFile: path) {
                Image(nsImage: image).resizable().scaledToFit().frame(width: 40, height: 40)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Mac MCP").font(.system(size: 17, weight: .semibold))
                Text("本机连接控制中心").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
    }
}

private struct PageLayout<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.system(size: 27, weight: .semibold))
                    Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
                }
                content
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct PanelCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .macMCPGlass(cornerRadius: 16)
    }
}

private extension View {
    @ViewBuilder
    func macMCPGlass(cornerRadius: CGFloat) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
        } else {
            self
                .background(.regularMaterial)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius).stroke(Color(nsColor: .separatorColor).opacity(0.5)))
        }
        #else
        self
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius).stroke(Color(nsColor: .separatorColor).opacity(0.5)))
        #endif
    }
}

private struct StatusTile: View {
    let title: String
    let icon: String
    let state: ServiceState

    private var color: Color {
        switch state.level { case .checking: .blue; case .healthy: .green; case .warning: .orange; case .failed: .red }
    }

    var body: some View {
        PanelCard {
            HStack(alignment: .top, spacing: 13) {
                Image(systemName: icon).font(.system(size: 18, weight: .semibold)).foregroundStyle(color).frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    Text(state.detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Circle().fill(color).frame(width: 8, height: 8).padding(.top, 5)
            }
        }
    }
}

private struct OverviewView: View {
    @EnvironmentObject private var runtime: RuntimeManager
    var body: some View {
        PageLayout(title: "状态总览", subtitle: "本机服务、隧道与公网 MCP 端点") {
            LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 14) {
                StatusTile(title: "本地 Runtime", icon: "desktopcomputer", state: runtime.local)
                StatusTile(title: "公网 HTTPS", icon: "globe.asia.australia", state: runtime.publicEndpoint)
                StatusTile(title: "frpc 隧道", icon: "arrow.left.arrow.right", state: runtime.tunnel)
                StatusTile(title: "MCP 协议", icon: "point.3.connected.trianglepath.dotted", state: runtime.mcp)
            }
            PanelCard {
                VStack(alignment: .leading, spacing: 12) {
                    Text("连接地址").font(.system(size: 14, weight: .semibold))
                    HStack {
                        Label(runtime.displayMCPURL, systemImage: "lock.shield.fill")
                            .font(.body)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("复制", systemImage: "doc.on.doc") { runtime.copyMCPURL() }
                    }
                }
            }
            HStack {
                Button("刷新状态", systemImage: "arrow.clockwise") { Task { await runtime.refresh() } }
                Button("重启本地服务", systemImage: "restart") { runtime.restartLocal() }
                Button("重启公网隧道", systemImage: "network") { runtime.restartTunnel() }
                Spacer()
                Text("更新于 \(runtime.lastRefresh.formatted(date: .omitted, time: .standard))").font(.caption).foregroundStyle(.secondary)
            }
            .buttonStyle(.bordered)
        }
    }
}

private struct IntegrationsView: View {
    @EnvironmentObject private var runtime: RuntimeManager
    var body: some View {
        PageLayout(title: "平台接入", subtitle: "同一个标准 MCP 地址可同时连接 ChatGPT 与 Claude") {
            PlatformCard(
                name: "ChatGPT",
                iconResource: "platform-chatgpt",
                tint: Color(red: 0.08, green: 0.55, blue: 0.44),
                steps: ["打开 设置 → Apps & Connectors → Advanced settings", "开启 Developer mode，然后创建新 App", "Server URL 填入下方地址，Authentication 选择 None"]
            )
            PlatformCard(
                name: "Claude",
                iconResource: "platform-claude",
                tint: Color(red: 0.86, green: 0.40, blue: 0.22),
                steps: ["打开 Settings → Connectors", "选择 Add custom connector", "名称填写 Mac MCP，远程 MCP URL 填入下方地址，无需 OAuth"]
            )
            PanelCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("MCP Server URL").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Label(runtime.displayMCPURL, systemImage: "lock.shield.fill")
                            .font(.body)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("复制地址", systemImage: "doc.on.doc") { runtime.copyMCPURL() }
                    }
                    Divider()
                    Label("路径中的随机密钥就是当前私有访问凭据。更新地址后，两边都需要重新填写。", systemImage: "key.fill")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("更新私有地址", systemImage: "arrow.triangle.2.circlepath") { runtime.rotateSecret() }
                    .buttonStyle(.bordered)
                Spacer()
            }
        }
    }
}

private struct PlatformCard: View {
    let name: String
    let iconResource: String
    let tint: Color
    let steps: [String]
    var body: some View {
        PanelCard {
            HStack(alignment: .top, spacing: 16) {
                if let path = Bundle.main.path(forResource: iconResource, ofType: "png"),
                   let image = NSImage(contentsOfFile: path) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 44, height: 44)
                }
                VStack(alignment: .leading, spacing: 11) {
                    Text(name).font(.system(size: 18, weight: .semibold))
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .top, spacing: 9) {
                            Text("\(index + 1)").font(.caption.bold()).foregroundStyle(.white).frame(width: 20, height: 20).background(tint).clipShape(Circle())
                            Text(step).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                Spacer()
            }
        }
    }
}

private struct PermissionsView: View {
    @EnvironmentObject private var runtime: RuntimeManager
    var body: some View {
        PageLayout(title: "功能权限", subtitle: "这些开关直接控制 MCP 实际暴露的工具与访问边界") {
            PanelCard {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("审批与执行档位").font(.system(size: 14, weight: .semibold))
                        Text("出厂默认工作区档；无限制档仅在本机开启且 1 小时后自动回退").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: $runtime.permissionLevel) {
                        Text("只读安全").tag("safe")
                        Text("工作区").tag("workspace")
                        Text("可信仓库").tag("trusted")
                        Text("临时无限制").tag("unrestricted")
                    }
                    .pickerStyle(.menu).frame(width: 150)
                    Button("应用") { runtime.savePermissionLevel() }.buttonStyle(.borderedProminent)
                }
            }
            PanelCard {
                VStack(spacing: 0) {
                    ForEach(Array(RuntimeManager.featureOptions.enumerated()), id: \.element.id) { index, option in
                        Toggle(isOn: Binding(get: { runtime.features[option.id] ?? false }, set: { runtime.features[option.id] = $0 })) {
                            HStack(spacing: 11) {
                                Image(systemName: option.risk ? "exclamationmark.shield" : "checkmark.shield").foregroundStyle(option.risk ? Color.orange : Color.green).frame(width: 24)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(option.title).font(.system(size: 13, weight: .medium))
                                    Text(option.detail).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .toggleStyle(.switch)
                        .padding(.vertical, 12)
                        if index < RuntimeManager.featureOptions.count - 1 { Divider() }
                    }
                }
            }
            HStack {
                Button("保存", systemImage: "square.and.arrow.down") { runtime.saveFeatures(restart: false) }
                Button("保存并重启", systemImage: "restart") { runtime.saveFeatures(restart: true) }.buttonStyle(.borderedProminent)
                Spacer()
            }
            .buttonStyle(.bordered)
        }
    }
}

private struct SecurityView: View {
    @EnvironmentObject private var runtime: RuntimeManager
    var body: some View {
        PageLayout(title: "安全边界", subtitle: "区分操作系统强制、应用策略和尚未配置的系统能力") {
            PanelCard {
                VStack(spacing: 0) {
                    ForEach(Array(runtime.runtimeChecks.enumerated()), id: \.element.id) { index, check in
                        HStack(spacing: 13) {
                            Image(systemName: check.active ? (check.enforced ? "checkmark.shield.fill" : "exclamationmark.shield.fill") : "shield.slash")
                                .foregroundStyle(check.active && check.enforced ? Color.green : Color.orange).frame(width: 28)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(check.title).font(.system(size: 13, weight: .semibold))
                                Text(check.detail).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(check.active && check.enforced ? "已强制" : "未配置")
                                .font(.caption.bold()).foregroundStyle(check.active && check.enforced ? Color.green : Color.orange)
                        }
                        .padding(.vertical, 11)
                        if index < runtime.runtimeChecks.count - 1 { Divider() }
                    }
                }
            }
            PanelCard {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Agent 默认在隔离 worktree 中运行，完成后只生成 diff。", systemImage: "arrow.triangle.branch")
                    Label("Runtime 永不暴露通用 root shell、强制 push 或密码读取工具。", systemImage: "lock.fill")
                    Label("系统级独立账户与 pf 需要管理员授权；未安装前不会被标记为强制边界。", systemImage: "person.badge.key")
                }.font(.system(size: 13))
            }
            Button("刷新边界状态", systemImage: "arrow.clockwise") { runtime.refreshCoreData() }.buttonStyle(.bordered)
        }
    }
}

private struct JobsView: View {
    @EnvironmentObject private var runtime: RuntimeManager
    var body: some View {
        PageLayout(title: "任务中心", subtitle: "持久 Job、隔离 Agent 与终端会话的运行记录") {
            if runtime.recentJobs.isEmpty {
                PanelCard {
                    VStack(spacing: 9) {
                        Image(systemName: "terminal").font(.system(size: 28)).foregroundStyle(.secondary)
                        Text("暂无任务").font(.system(size: 14, weight: .semibold))
                        Text("通过 MCP 启动 Job 或 Agent 后会显示在这里").font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity).padding(.vertical, 18)
                }
            } else {
                ForEach(Array(runtime.recentJobs.enumerated()), id: \.offset) { _, job in
                    PanelCard {
                        HStack(alignment: .top, spacing: 13) {
                            Image(systemName: job["kind"] as? String == "agent" ? "cpu" : "terminal").font(.system(size: 18)).frame(width: 26)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(job["command_label"] as? String ?? "任务").font(.system(size: 13, weight: .semibold)).lineLimit(2)
                                Text(job["id"] as? String ?? "").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                                Text(job["cwd"] as? String ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Text(job["status"] as? String ?? "unknown").font(.caption.bold()).foregroundStyle(job["status"] as? String == "completed" ? Color.green : Color.orange)
                        }
                    }
                }
            }
            Button("刷新任务", systemImage: "arrow.clockwise") { runtime.refreshCoreData() }.buttonStyle(.bordered)
        }
    }
}

private struct AuditView: View {
    @EnvironmentObject private var runtime: RuntimeManager
    var body: some View {
        PageLayout(title: "审计记录", subtitle: "命令、凭据和环境变量在落盘前完成脱敏") {
            PanelCard {
                VStack(alignment: .leading, spacing: 0) {
                    if runtime.recentAudit.isEmpty {
                        Text("暂无审计记录").foregroundStyle(.secondary).padding(.vertical, 14)
                    }
                    ForEach(Array(runtime.recentAudit.enumerated()), id: \.offset) { index, row in
                        HStack(alignment: .top, spacing: 12) {
                            Circle().fill((row["decision"] as? String) == "deny" ? Color.red : Color.green).frame(width: 7, height: 7).padding(.top, 5)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(row["subject"] as? String ?? "runtime") · \(row["action"] as? String ?? "event")").font(.system(size: 12, weight: .semibold))
                                Text(row["resource"] as? String ?? "").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            Text(row["created_at"] as? String ?? "").font(.caption2).foregroundStyle(.secondary)
                        }.padding(.vertical, 8)
                        if index < runtime.recentAudit.count - 1 { Divider() }
                    }
                }
            }
            HStack {
                Button("刷新", systemImage: "arrow.clockwise") { runtime.refreshCoreData() }
                Button("清空记录", systemImage: "trash", role: .destructive) { runtime.clearAudit() }
                Spacer()
            }.buttonStyle(.bordered)
        }
    }
}

private struct TunnelView: View {
    @EnvironmentObject private var runtime: RuntimeManager
    private let fields = [("serverAddr", "服务器地址"), ("serverPort", "frps 端口"), ("auth.token", "连接 Token"), ("localPort", "本地端口"), ("remotePort", "远端端口")]
    var body: some View {
        PageLayout(title: "公网隧道", subtitle: "应用内置 frpc，将本机 MCP 服务连接到你的公网服务器") {
            PanelCard {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 14) {
                    GridRow {
                        Text("公网 HTTPS 地址").font(.system(size: 13, weight: .medium)).frame(width: 110, alignment: .leading)
                        TextField("https://mcp.example.com", text: $runtime.publicBaseURL)
                    }
                    ForEach(fields, id: \.0) { key, label in
                        GridRow {
                            Text(label).font(.system(size: 13, weight: .medium)).frame(width: 110, alignment: .leading)
                            if key == "auth.token" {
                                SecureField("", text: Binding(get: { runtime.tunnelConfig[key] ?? "" }, set: { runtime.tunnelConfig[key] = $0 }))
                            } else {
                                TextField("", text: Binding(get: { runtime.tunnelConfig[key] ?? "" }, set: { runtime.tunnelConfig[key] = $0 }))
                            }
                        }
                    }
                }
                .textFieldStyle(.roundedBorder)
            }
            HStack {
                Button("保存", systemImage: "square.and.arrow.down") { runtime.saveTunnelConfig(restart: false) }
                Button("保存并重启隧道", systemImage: "restart") { runtime.saveTunnelConfig(restart: true) }.buttonStyle(.borderedProminent)
                Spacer()
            }
            .buttonStyle(.bordered)
        }
    }
}

private struct LogsView: View {
    @EnvironmentObject private var runtime: RuntimeManager
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("运行日志").font(.system(size: 27, weight: .semibold))
                    Text("本地 Runtime、frpc 和自启动服务的最新输出").font(.system(size: 13)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("刷新", systemImage: "arrow.clockwise") { runtime.loadLogs() }
            }
            ScrollView([.vertical, .horizontal]) {
                Text(runtime.logText).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .topLeading).padding(16)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)))
        }
        .padding(28)
    }
}

private struct SettingsView: View {
    @EnvironmentObject private var runtime: RuntimeManager
    var body: some View {
        PageLayout(title: "服务设置", subtitle: "后台服务与登录启动管理") {
            PanelCard {
                VStack(alignment: .leading, spacing: 14) {
                    Label("关闭窗口后，菜单栏和 MCP 后台服务会继续运行。", systemImage: "menubar.rectangle")
                    Divider()
                    Text("数据目录").font(.caption).foregroundStyle(.secondary)
                    Text(runtime.runtimeRoot.path).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }
            HStack {
                Button("安装登录自启动", systemImage: "power") { runtime.installAutostart() }
                Button("卸载登录自启动", systemImage: "poweroff") { runtime.uninstallAutostart() }
                Button("打开数据目录", systemImage: "folder") { runtime.openRuntimeFolder() }
                Spacer()
            }
            .buttonStyle(.bordered)
            PanelCard {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("退出控制中心").font(.system(size: 14, weight: .semibold))
                        Text("MCP Runtime 与 frpc 会保持运行。下次可从“应用程序”重新打开。").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("退出", role: .destructive) { NSApp.terminate(nil) }
                }
            }
        }
    }
}
