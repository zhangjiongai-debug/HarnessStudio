import Foundation

/// Where the sidebar visibility control should appear.
enum SidebarToggleLayout {
    static let accessibilityID = "harnessstudio.sidebar-toggle"

    /// When the sidebar column is hidden, its header button is gone, so the
    /// detail toolbar must offer a control that can open the sidebar again.
    static func showReopenControl(sidebarHidden: Bool) -> Bool {
        sidebarHidden
    }
}
