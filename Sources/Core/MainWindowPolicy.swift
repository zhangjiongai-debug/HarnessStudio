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
}
