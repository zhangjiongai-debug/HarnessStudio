import AppKit
import SwiftUI

// Real-window check (development only). Hosts the production ContentView inside a real SwiftUI
// `Window` scene, so the real NSToolbar / title bar are created. It captures the actual window in
// both sidebar states and dumps every sidebar-toggle-looking control found in the title bar.
// Output: /tmp/harnessstudio-real-shown.png, /tmp/harnessstudio-real-hidden.png, plus a report.

@MainActor
final class HostDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
enum HostRunner {
    static var window: NSWindow? {
        NSApp.windows.first { $0.canBecomeMain && !($0 is NSPanel) }
    }

    static func capture(_ path: String) {
        guard let window else { print("no window"); return }
        typealias CaptureFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        if let h = dlopen(nil, RTLD_NOW), let sym = dlsym(h, "CGWindowListCreateImage") {
            let fn = unsafeBitCast(sym, to: CaptureFn.self)
            if let img = fn(.null, 1 << 3, UInt32(window.windowNumber), (1 << 0) | (1 << 3))?.takeRetainedValue(), img.width > 10 {
                writePNG(NSBitmapImageRep(cgImage: img), to: path)
                return
            }
        }
        print("capture failed for \(path)")
    }

    /// Every control in the window frame whose accessibility id/label/image/help suggests a sidebar toggle.
    static func report(_ state: String) {
        guard let window, let frameView = window.contentView?.superview else { return }
        print("=== \(state) === window width \(Int(window.frame.width))")
        var stack: [NSView] = [frameView]
        var found = 0
        while let v = stack.popLast() {
            stack.append(contentsOf: v.subviews)
            guard let b = v as? NSButton else { continue }
            let img = b.image?.accessibilityDescription ?? ""
            let label = b.accessibilityLabel() ?? ""
            let id = b.accessibilityIdentifier()
            let hay = (img + "|" + label + "|" + id + "|" + b.toolTip.map { $0 } .debugDescription).lowercased()
            guard hay.contains("sidebar") || hay.contains("侧边栏") else { continue }
            let r = b.convert(b.bounds, to: nil)
            // y from window top
            let top = window.frame.height - r.maxY
            print(String(format: "  button x=%.0f..%.0f top=%.0f h=%.0f hidden=%@ (chain hidden=%@) id='%@' label='%@' img='%@'",
                         r.minX, r.maxX, top, r.height, b.isHidden ? "Y" : "n", b.isHiddenOrHasHiddenAncestor ? "Y" : "n", id, label, img))
            if !b.isHiddenOrHasHiddenAncestor { found += 1 }
        }
        for acc in window.titlebarAccessoryViewControllers {
            let r = acc.view.convert(acc.view.bounds, to: nil)
            print(String(format: "  accessory %@ x=%.0f..%.0f top=%.0f hidden=%@", acc.identifier?.rawValue ?? "?", r.minX, r.maxX, window.frame.height - r.maxY, acc.view.isHiddenOrHasHiddenAncestor ? "Y" : "n"))
        }
        if let toolbar = window.toolbar {
            print("  toolbar items: " + toolbar.items.map { $0.itemIdentifier.rawValue }.joined(separator: ", "))
        }
        print("  VISIBLE sidebar-toggle-like buttons: \(found)")
        // Assertions: exactly one toggle (our accessory), no system toggle item, positioned in the title bar
        // beside the traffic lights and, while the sidebar is shown, inside the sidebar column.
        let accessories = window.titlebarAccessoryViewControllers.filter { $0.identifier?.rawValue == "harnessstudio.sidebar-toggle-accessory" }
        check(accessories.count == 1, "\(state): exactly one toggle accessory (found \(accessories.count))")
        let systemItems = (window.toolbar?.items ?? []).filter {
            let id = $0.itemIdentifier.rawValue.lowercased()
            return id.contains("togglesidebar") || id.contains("sidebartoggle")
        }
        check(systemItems.isEmpty, "\(state): no system sidebar toggle in the toolbar (found \(systemItems.count))")
        let toolbarButtons = (window.toolbar?.items ?? []).count
        check(toolbarButtons == 1, "\(state): only Settings remains in the top-right toolbar (found \(toolbarButtons))")
        check(found == 0, "\(state): no other visible sidebar-looking button (found \(found))")
        if let acc = accessories.first {
            let r = acc.view.convert(acc.view.bounds, to: nil)
            check(r.minX > 70 && r.minX < 120, "\(state): toggle sits right of the traffic lights (x=\(Int(r.minX)))")
            if state.hasPrefix("sidebar shown") { check(r.maxX < 220, "\(state): toggle is inside the left column (maxX=\(Int(r.maxX)), column ~260)") }
        }
    }


    // MARK: accessibility / hit-testing helpers

    private static func ask(_ o: NSObject, _ name: String) -> Any? {
        let sel = NSSelectorFromString(name)
        guard o.responds(to: sel) else { return nil }
        return o.perform(sel)?.takeUnretainedValue()
    }

    static func axElements(_ root: NSObject, depth: Int = 0, into out: inout [NSObject]) {
        guard depth < 12 else { return }
        out.append(root)
        for k in (ask(root, "accessibilityChildren") as? [Any]) ?? [] {
            if let o = k as? NSObject { axElements(o, depth: depth + 1, into: &out) }
        }
        if let v = root as? NSView { for sv in v.subviews { axElements(sv, depth: depth + 1, into: &out) } }
    }

    static var failures = 0
    static func check(_ ok: Bool, _ msg: String) {
        print(ok ? "  PASS \(msg)" : "  FAIL \(msg)")
        if !ok { failures += 1 }
    }

    static var accessoryHost: NSView? {
        window?.titlebarAccessoryViewControllers.first { $0.identifier?.rawValue == "harnessstudio.sidebar-toggle-accessory" }?.view
    }

    /// Clicks the toggle with real mouse events delivered through the window (in-process, so no
    /// accessibility permission is needed): the same path a physical click takes.
    static func pressToggle() -> Bool {
        guard let window, let host = accessoryHost else { return false }
        let p = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
        func ev(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        guard let down = ev(.leftMouseDown), let up = ev(.leftMouseUp) else { return false }
        window.sendEvent(down)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        window.sendEvent(up)
        return true
    }

    /// Which view would receive a click at the center of the toggle?
    static func hitTestReport() {
        guard let window, let host = accessoryHost, let frameView = window.contentView?.superview else { return }
        let centerInWindow = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
        let p = frameView.convert(centerInWindow, from: nil)
        let hit = frameView.hitTest(p)
        var chain: [String] = []
        var v = hit
        while let c = v { chain.append(String(describing: type(of: c))); v = c.superview }
        print("  click hit chain at toggle center: " + chain.prefix(6).joined(separator: " < "))
        print("  click lands inside toggle accessory: \(hit.map { $0 === host || $0.isDescendant(of: host) } ?? false)")
    }

    /// Delivers mouseEntered/mouseExited to the toggle's hover tracker view (no real cursor movement),
    /// then the screenshot shows what hover looks like.
    static func hover(over: Bool) {
        guard let window, let host = accessoryHost else { return }
        var stack: [NSView] = [host]
        var trackers = 0
        while let v = stack.popLast() {
            stack.append(contentsOf: v.subviews)
            guard String(describing: type(of: v)).contains("TrackerView") else { continue }
            trackers += 1
            let center = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
            guard let e = NSEvent.enterExitEvent(with: over ? .mouseEntered : .mouseExited, location: center, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, trackingNumber: 0, userData: nil) else { continue }
            if over { v.mouseEntered(with: e) } else { v.mouseExited(with: e) }
        }
        print("  hover \(over ? "enter" : "exit") sent to \(trackers) tracker view(s)")
    }

    static func run() {
        let t: (Double, @escaping @MainActor () -> Void) -> Void = { d, f in DispatchQueue.main.asyncAfter(deadline: .now() + d) { MainActor.assumeIsolated { f() } } }
        t(2.5) {
            report("sidebar shown")
            hitTestReport()
            capture("/tmp/harnessstudio-real-shown.png")
            hover(over: true)
        }
        t(3.5) { capture("/tmp/harnessstudio-real-shown-hover.png"); hover(over: false) }
        t(4.5) {
            print("press toggle (sidebar shown -> hidden): \(pressToggle())")
        }
        t(6.5) {
            report("sidebar hidden (after pressing the button)")
            hitTestReport()
            capture("/tmp/harnessstudio-real-hidden.png")
            print("press toggle (hidden -> shown): \(pressToggle())")
        }
        t(8.5) {
            report("sidebar shown again (after pressing the button)")
            capture("/tmp/harnessstudio-real-reshown.png")
            print(failures == 0 ? "WINDOW CHECK PASSED" : "WINDOW CHECK FAILED: \(failures)")
            exit(failures == 0 ? 0 : 1)
        }
    }
}

@MainActor
func writePNG(_ rep: NSBitmapImageRep, to path: String) {
    guard let png = rep.representation(using: .png, properties: [:]) else { print("png failed"); return }
    try? png.write(to: URL(fileURLWithPath: path))
    print("wrote \(path) \(rep.pixelsWide)x\(rep.pixelsHigh)")
}

@main
struct WindowHostApp: App {
    @NSApplicationDelegateAdaptor(HostDelegate.self) private var delegate
    @StateObject private var model: AppModel

    init() {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("harnessstudio-host-\(UUID().uuidString.prefix(6))")
        let support = root.appendingPathComponent("support")
        let workspacesRoot = root.appendingPathComponent("workspaces")
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        var cfg = AppConfig()
        cfg.profiles = [ProviderProfile.presets[0]]
        cfg.selectedProfileID = cfg.profiles[0].id
        cfg.workspacePath = workspacesRoot.appendingPathComponent("default").path
        cfg.settings.autoExtractMemory = false
        try? JSONEncoder().encode(cfg).write(to: support.appendingPathComponent("config.json"))
        _model = StateObject(wrappedValue: AppModel(supportDir: support, workspacesRoot: workspacesRoot))
    }

    var body: some Scene {
        Window("HarnessStudio", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 1000, minHeight: 640)
                .onAppear { HostRunner.run() }
        }
        .defaultSize(width: 1220, height: 700)
    }
}
