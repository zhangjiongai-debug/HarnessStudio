import AppKit
import Sparkle
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    let updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct HarnessStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("HarnessStudio") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 1000, minHeight: 640)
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
