import Foundation

/// Identifiers for the single sidebar toggle (a leading title-bar accessory).
enum SidebarToggleLayout {
    static let accessibilityID = "harnessstudio.sidebar-toggle"
    static let accessoryID = "harnessstudio.sidebar-toggle-accessory"

    /// The toggle is never a toolbar item, so nothing can duplicate it when the sidebar hides.
    static let isToolbarItem = false
}
