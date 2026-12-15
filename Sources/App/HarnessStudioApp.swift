import AppKit
import Sparkle
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    let updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    /// Prevents two quick Dock clicks from both deciding to open a window.
    private var openInFlight = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        FrontAppTracker.shared.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    // Red close button hides the window only; the app stays running. ⌘Q quits.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // Clicking the Dock icon shows the existing main window, or opens the single
    // `Window` scene if it was actually destroyed. Never more than one main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        revealOrOpenMainWindow()
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func revealOrOpenMainWindow() {
        let windows = Self.mainWindows()
        if let window = windows.first {
            MainWindowChrome.shared.cancelPendingHide()
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            for extra in windows.dropFirst() { extra.orderOut(nil) }
            openInFlight = false
            return
        }
        guard MainWindowPolicy.shouldCreateWindow(existingCount: 0, openInFlight: openInFlight) else { return }
        openInFlight = true
        MainWindowOpener.shared.open?()
        DispatchQueue.main.async { [weak self] in
            if !Self.mainWindows().isEmpty {
                self?.openInFlight = false
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    self?.openInFlight = false
                }
            }
        }
    }

    static func mainWindows() -> [NSWindow] {
        NSApp.windows.filter { window in
            MainWindowPolicy.isMainWindow(
                identifier: window.identifier?.rawValue,
                title: window.title,
                isPanel: window is NSPanel,
                canBecomeMain: window.canBecomeMain,
                levelIsNormal: window.level == .normal
            )
        }
    }
}

/// Holds SwiftUI's `openWindow` in case the single `Window` scene was destroyed.
enum MainWindowOpener {
    static let shared = Hook()
    final class Hook {
        var open: (() -> Void)?
    }
}

private struct MainWindowOpenHook: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        MainWindowConfigurator()
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onAppear {
                MainWindowOpener.shared.open = { openWindow(id: "main") }
            }
    }
}

private struct MainWindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        view.isHidden = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            if let window = view.window {
                MainWindowChrome.shared.attach(to: window)
            }
        }
    }
}

@main
struct HarnessStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        // A single-instance scene: unlike WindowGroup, this cannot spawn a second main window.
        Window("HarnessStudio", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .background(MainWindowOpenHook())
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    for s in model.sessions { s.persist() }
                    model.shutdownAll()
                }
        }
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { appDelegate.updaterController.checkForUpdates(nil) }
            }
            CommandGroup(after: .windowArrangement) {
                Button("显示 AI 浏览器") { model.showBrowserManually() }.keyboardShortcut("b", modifiers: [.command, .option])
            }
            CommandGroup(replacing: .newItem) {
                Button("新建会话") { model.newSession() }.keyboardShortcut("n", modifiers: .command)
                Button("复制当前会话") { if let id = model.selectedSessionID { model.duplicateSession(id) } }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                Divider()
                Button("新建工作区…") { model.showNewWorkspaceSheet = true }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Button("打开本地目录…") { _ = model.chooseExternalWorkspace() }
                    .keyboardShortcut("o", modifiers: .command)
            }
            CommandMenu("智能体") {
                Button("停止当前会话") { model.selectedSession?.stop() }.keyboardShortcut(".", modifiers: .command)
                Button("显示/隐藏检查器") {
                    withAnimation(.easeInOut(duration: 0.16)) { model.showInspector.toggle() }
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                Button("显示/隐藏侧边栏") {
                    NotificationCenter.default.post(name: .harnessToggleSidebar, object: nil)
                }
                .keyboardShortcut("s", modifiers: [.command, .control])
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
