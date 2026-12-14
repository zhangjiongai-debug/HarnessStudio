import AppKit
import ApplicationServices

/// Remembers the app the user was working in before HarnessStudio, so voice input can read
/// that app's on-screen text as recognition context.
@MainActor
final class FrontAppTracker {
    static let shared = FrontAppTracker()
    private(set) var lastExternalPID: pid_t?
    private var token: NSObjectProtocol?
    private let me = ProcessInfo.processInfo.processIdentifier

    func start() {
        guard token == nil else { return }
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != me {
            lastExternalPID = front.processIdentifier
        }
        token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.activationPolicy == .regular else { return }
            let pid = app.processIdentifier
            MainActor.assumeIsolated {
                guard let self, pid != self.me else { return }
                self.lastExternalPID = pid
            }
        }
    }

    /// The last other app that is still running, else the owner of the topmost on-screen window of another app.
    func targetPID() -> pid_t? {
        if let pid = lastExternalPID, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated { return pid }
        return ScreenContext.topWindowOwner(excluding: me)
    }
}

/// Text read from another app through the Accessibility API, in priority order.
struct ScreenSnapshot: Sendable {
    /// Selected text, then the focused element's text (around the caret when long).
    var primary: [String] = []
    var windowTitle: String?
    /// Visible static texts / fields / links in the focused window, in reading order.
    var texts: [String] = []
}

enum ScreenContext {
    /// Hard cap on the walk, so recording stop never waits long for context.
    static let walkSeconds: TimeInterval = 0.8
    static let nodeLimit = 500
    static let characterBudget = 1600
    static let enabledKey = "voiceScreenContext"
    private static let promptedKey = "voiceScreenContextPrompted"

    /// Off only when the user set the defaults key to false.
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    static var trusted: Bool { AXIsProcessTrusted() }

    /// Shows the system Accessibility prompt, once per installation. Returns the current trust.
    @discardableResult
    static func promptOnce() -> Bool {
        if AXIsProcessTrusted() { return true }
        guard !UserDefaults.standard.bool(forKey: promptedKey) else { return false }
        UserDefaults.standard.set(true, forKey: promptedKey)
        return AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    static func topWindowOwner(excluding me: pid_t) -> pid_t? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for window in list {
            guard (window[kCGWindowLayer as String] as? Int) == 0,
                  let pid = window[kCGWindowOwnerPID as String] as? Int, pid_t(pid) != me else { continue }
            return pid_t(pid)
        }
        return nil
    }

    /// Reads the app's focused window. Runs off the main thread; every AX call is bounded by a
    /// messaging timeout and the walk by walkSeconds / nodeLimit / characterBudget.
    static func capture(pid: pid_t) -> ScreenSnapshot {
        var snapshot = ScreenSnapshot()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        // Chromium / Electron only build their accessibility tree when asked (no-op for other apps).
        _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        if let focused = element(app, kAXFocusedUIElementAttribute), !isSecure(focused) {
            if let selected = string(focused, kAXSelectedTextAttribute), !selected.isEmpty { snapshot.primary.append(selected) }
            if let value = string(focused, kAXValueAttribute), !value.isEmpty {
                snapshot.primary.append(excerpt(value, caret: caretLocation(focused)))
            }
        }
        if let window = element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute) {
            AXUIElementSetMessagingTimeout(window, 0.3)
            snapshot.windowTitle = string(window, kAXTitleAttribute)
            var budget = Budget(deadline: Date().addingTimeInterval(walkSeconds))
            walk(window, depth: 0, budget: &budget, into: &snapshot.texts)
        }
        return snapshot
    }

    // MARK: Walk

    private struct Budget {
        let deadline: Date
        var nodes = 0
        var characters = 0
        var exhausted: Bool { nodes >= ScreenContext.nodeLimit || characters >= ScreenContext.characterBudget || Date() > deadline }
    }

    private static let textRoles: Set<String> = ["AXStaticText", "AXTextField", "AXTextArea", "AXHeading", "AXLink"]

    private static func walk(_ el: AXUIElement, depth: Int, budget: inout Budget, into out: inout [String]) {
        guard depth < 16, !budget.exhausted else { return }
        budget.nodes += 1
        if let role = string(el, kAXRoleAttribute), textRoles.contains(role), !isSecure(el) {
            let text = string(el, kAXValueAttribute) ?? string(el, kAXTitleAttribute) ?? string(el, kAXDescriptionAttribute)
            if let text {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.count >= 2 {
                    let piece = String(trimmed.prefix(200))
                    out.append(piece)
                    budget.characters += piece.count
                }
            }
        }
        guard let children = attribute(el, kAXChildrenAttribute) as? [AXUIElement] else { return }
        for child in children {
            if budget.exhausted { return }
            walk(child, depth: depth + 1, budget: &budget, into: &out)
        }
    }

    // MARK: AX helpers

    private static func attribute(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func string(_ el: AXUIElement, _ name: String) -> String? { attribute(el, name) as? String }

    private static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(el, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// Password fields are never read.
    private static func isSecure(_ el: AXUIElement) -> Bool {
        string(el, kAXSubroleAttribute) == "AXSecureTextField" || string(el, kAXRoleAttribute) == "AXSecureTextField"
    }

    private static func caretLocation(_ el: AXUIElement) -> Int? {
        guard let value = attribute(el, kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range.location
    }

    /// At most 400 characters of a long value, centred on the caret when known (else the start).
    private static func excerpt(_ value: String, caret: Int?) -> String {
        let chars = Array(value)
        guard chars.count > 400 else { return value }
        let centre = min(max(caret ?? 0, 0), chars.count)
        let start = min(max(centre - 200, 0), chars.count - 400)
        return String(chars[start..<start + 400])
    }
}
