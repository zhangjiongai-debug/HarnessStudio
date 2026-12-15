import Foundation

/// Identifiers for the single sidebar toggle (a leading title-bar accessory).
enum SidebarToggleLayout {
    static let accessibilityID = "harnessstudio.sidebar-toggle"
    static let accessoryID = "harnessstudio.sidebar-toggle-accessory"

    /// The toggle is never a toolbar item, so nothing can duplicate it when the sidebar hides.
    static let isToolbarItem = false
}

/// Right inspector menu items in display order.
enum InspectorTab: String, CaseIterable, Identifiable {
    case workspace, changes, browser, tasks, memory, skills, mcp, schedule, background, team, workflow, approvals, activity
    static let menuItems: [Self] = [.changes, .browser, .tasks, .schedule, .background, .team, .approvals, .activity]
    var id: String { rawValue }
    var title: String {
        switch self {
        case .workspace: return "工作区"
        case .changes: return "变更"
        case .browser: return "浏览器"
        case .tasks: return "任务图"
        case .memory: return "记忆"
        case .skills: return "技能"
        case .mcp: return "MCP"
        case .schedule: return "定时"
        case .background: return "后台"
        case .team: return "团队"
        case .workflow: return "工作流"
        case .approvals: return "审批"
        case .activity: return "活动"
        }
    }
    var icon: String {
        switch self {
        case .workspace: return "folder"
        case .changes: return "arrow.triangle.branch"
        case .browser: return "globe"
        case .tasks: return "point.3.connected.trianglepath.dotted"
        case .memory: return "brain"
        case .skills: return "book.closed"
        case .mcp: return "puzzlepiece.extension"
        case .schedule: return "clock"
        case .background: return "gearshape.2"
        case .team: return "person.3"
        case .workflow: return "flowchart"
        case .approvals: return "hand.raised"
        case .activity: return "list.bullet.rectangle"
        }
    }
}
