import AppKit

/// Hide the main window on red-close / ⌘W instead of destroying it, so a later
/// Dock click can order the same window front (and cannot create a second one).
final class MainWindowChrome: NSObject, NSWindowDelegate {
    static let shared = MainWindowChrome()
    private weak var window: NSWindow?
    private weak var original: NSWindowDelegate?
    /// Set while a close request is waiting for the fullscreen Space to exit.
    private var hideAfterFullScreenExit = false

    func attach(to window: NSWindow) {
        window.isReleasedWhenClosed = false
        if self.window === window, window.delegate === self { return }
        if window.delegate !== self {
            original = window.delegate
            window.delegate = self
        }
        self.window = window
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if original?.windowShouldClose?(sender) == false { return false }
        switch MainWindowPolicy.closeAction(isFullScreen: sender.styleMask.contains(.fullScreen)) {
        case .hideNow:
            sender.orderOut(nil)
        case .exitFullScreenThenHide:
            // Hiding a fullscreen window directly leaves its Space behind as a
            // black screen. Leave fullscreen first; windowDidExitFullScreen
            // hides the window after the transition.
            if !hideAfterFullScreenExit {
                hideAfterFullScreenExit = true
                sender.toggleFullScreen(nil)
            }
        }
        return false
    }

    func cancelPendingHide() {
        hideAfterFullScreenExit = false
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        original?.windowDidExitFullScreen?(notification)
        guard hideAfterFullScreenExit,
              let window = notification.object as? NSWindow,
              window === self.window else { return }
        hideAfterFullScreenExit = false
        // Let AppKit finish collapsing the fullscreen Space before hiding.
        DispatchQueue.main.async {
            window.orderOut(nil)
        }
    }

    override func responds(to aSelector: Selector) -> Bool {
        if super.responds(to: aSelector) { return true }
        return original?.responds(to: aSelector) ?? false
    }

    override func forwardingTarget(for aSelector: Selector) -> Any? {
        original
    }
}
