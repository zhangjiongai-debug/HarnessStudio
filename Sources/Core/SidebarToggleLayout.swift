import Foundation

/// Identifiers for the single sidebar toggle (a leading title-bar accessory).
enum SidebarToggleLayout {
    static let accessibilityID = "harnessstudio.sidebar-toggle"
    static let accessoryID = "harnessstudio.sidebar-toggle-accessory"

    /// The toggle is never a toolbar item, so nothing can duplicate it when the sidebar hides.
    static let isToolbarItem = false
}

/// Right-side VS Code-style activity rail tabs and expand/collapse transitions.
enum InspectorTab: String, CaseIterable, Identifiable {
    case plan, changes, tasks, memory, skills, mcp, schedule, background, team, workflow, approvals, activity
    var id: String { rawValue }
    var title: String {
        switch self {
        case .plan: return "计划"
        case .changes: return "变更"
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
        case .plan: return "checklist"
        case .changes: return "arrow.triangle.branch"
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

enum InspectorRailLayout {
    static let railAccessibilityID = "harnessstudio.inspector-rail"
    /// Narrow icon-only width permanently reserved on the right edge of the window.
    static let collapsedWidth: CGFloat = 44
    /// Floating drawer width when the pointer hovers over the right rail (icon + label + badge).
    static let expandedWidth: CGFloat = 122

    static func itemAccessibilityID(_ tab: InspectorTab) -> String {
        "harnessstudio.inspector-tab.\(tab.rawValue)"
    }

    /// Hovering widens the visual floating rail leftward without changing `collapsedWidth` in layout.
    static func displayWidth(isHovered: Bool, forceExpanded: Bool = false) -> CGFloat {
        (isHovered || forceExpanded) ? expandedWidth : collapsedWidth
    }

    /// Clicking an item expands its panel on the left; clicking the already-open item collapses it;
    /// clicking a different item while open switches directly to that item's content.
    static func toggled(isPresented: Bool, current: InspectorTab, clicked: InspectorTab) -> (isPresented: Bool, tab: InspectorTab) {
        if isPresented && current == clicked {
            return (false, current)
        }
        return (true, clicked)
    }
}
