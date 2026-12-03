import AppKit
import Sparkle
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    let updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    // Red close button hides the window only; the app stays running. ⌘Q quits.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // Clicking the Dock icon brings the main window back (or opens a new one).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let window = Self.mainWindows().first {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            MainWindowOpener.shared.open?()
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    static func mainWindows() -> [NSWindow] {
        NSApp.windows.filter { window in
            guard !(window is NSPanel), window.canBecomeMain, window.level == .normal else { return false }
            let id = window.identifier?.rawValue ?? ""
            if id.localizedCaseInsensitiveContains("Settings") || id.localizedCaseInsensitiveContains("Preferences") {
                return false
            }
            let title = window.title
            if title.contains("设置") || title.localizedCaseInsensitiveContains("Settings") {
                return false
            }
            return true
        }
    }
}

/// Holds SwiftUI's `openWindow` so the Dock-reopen path can create a window
/// after the last `WindowGroup` window has been closed.
enum MainWindowOpener {
    static let shared = Hook()
    final class Hook {
        var open: (() -> Void)?
    }
}

private struct MainWindowOpenHook: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onAppear {
                MainWindowOpener.shared.open = { openWindow(id: "main") }
            }
    }
}

@main
struct HarnessStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("HarnessStudio", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 1000, minHeight: 640)
                .background(MainWindowOpenHook())
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    for s in model.sessions { s.save() }
                    model.harness.shutdown()
                }
        }
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { appDelegate.updaterController.checkForUpdates(nil) }
            }
            CommandGroup(replacing: .newItem) {
                Button("新建会话") { model.newSession() }.keyboardShortcut("n", modifiers: .command)
                Button("复制当前会话") { if let id = model.selectedSessionID { model.duplicateSession(id) } }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
            }
            CommandMenu("智能体") {
                Button("停止当前会话") { model.selectedSession?.stop() }.keyboardShortcut(".", modifiers: .command)
                Button("显示/隐藏检查器") { model.showInspector.toggle() }.keyboardShortcut("i", modifiers: [.command, .option])
                Divider()
                Button("在 Finder 中打开工作区") { model.revealWorkspace() }
            }
        }

        Settings {
            SettingsView()
                .environmentObject(model)
                .frame(width: 760, height: 560)
        }
    }
}
