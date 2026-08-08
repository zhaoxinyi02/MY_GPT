import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag, let window = sender.windows.first(where: { $0.canBecomeMain }) {
            window.makeKeyAndOrderFront(nil)
        }
        return true
    }
}

@main
struct MacMCPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var runtime = RuntimeManager()

    var body: some Scene {
        WindowGroup("Mac MCP", id: "main") {
            ContentView()
                .environmentObject(runtime)
                .frame(minWidth: 980, minHeight: 660)
        }
        .defaultSize(width: 1120, height: 760)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appTermination) {
                Button("退出 Mac MCP") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
        }

        MenuBarExtra {
            MenuBarMenu()
                .environmentObject(runtime)
        } label: {
            MenuBarIcon()
        }
        .menuBarExtraStyle(.menu)
    }
}

private struct MenuBarIcon: View {
    private var templateImage: NSImage? {
        guard let path = Bundle.main.path(forResource: "menubar-template", ofType: "png"),
              let source = NSImage(contentsOfFile: path),
              let image = source.copy() as? NSImage else { return nil }
        image.isTemplate = true
        image.size = NSSize(width: 18, height: 18)
        return image
    }

    var body: some View {
        if let image = templateImage {
            Image(nsImage: image)
                .renderingMode(.template)
                .frame(width: 18, height: 18)
        } else {
            Image(systemName: "point.3.connected.trianglepath.dotted")
        }
    }
}

private struct MenuBarMenu: View {
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var runtime: RuntimeManager

    var body: some View {
        Button("打开控制中心") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "main")
        }
        Divider()
        Label(runtime.overallStatusTitle, systemImage: runtime.isHealthy ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
        Button("复制 MCP 地址") { runtime.copyMCPURL() }
        Button("刷新状态") { Task { await runtime.refresh() } }
        Divider()
        Button("重启本地服务") { runtime.restartLocal() }
        Button("重启公网隧道") { runtime.restartTunnel() }
        Divider()
        Button("退出控制中心") { NSApp.terminate(nil) }
    }
}
