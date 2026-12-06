import Foundation

/// Pure rules for the single main window. The App layer uses these so Dock
/// reopen and close-to-hide never create a second HarnessStudio window.
enum MainWindowPolicy {
    static func isMainWindow(
        identifier: String?,
        title: String,
        isPanel: Bool,
        canBecomeMain: Bool,
        levelIsNormal: Bool
    ) -> Bool {
        guard !isPanel, canBecomeMain, levelIsNormal else { return false }
        let id = identifier ?? ""
        if id.localizedCaseInsensitiveContains("Settings")
            || id.localizedCaseInsensitiveContains("Preferences") {
            return false
        }
        if title.contains("设置") || title.localizedCaseInsensitiveContains("Settings") {
            return false
        }
        return true
    }

    /// Only create a window when none exist and no earlier reopen is still opening one.
    static func shouldCreateWindow(existingCount: Int, openInFlight: Bool) -> Bool {
        existingCount == 0 && !openInFlight
    }

    enum CloseAction: Equatable {
        /// The window is in a normal space: hiding it immediately is correct.
        case hideNow
        /// A fullscreen window owns a Space. Ordering it out first leaves that
        /// Space on screen as a black hole, so exit fullscreen and hide only
        /// once the transition has finished.
        case exitFullScreenThenHide
    }

    static func closeAction(isFullScreen: Bool) -> CloseAction {
        isFullScreen ? .exitFullScreenThenHide : .hideNow
    }
}
