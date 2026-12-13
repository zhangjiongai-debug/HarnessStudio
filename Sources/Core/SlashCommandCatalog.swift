import Foundation

/// One entry in the composer's slash-command menu.
struct SlashCommand: Identifiable, Equatable {
    /// Canonical command text, used for prefix matching (e.g. "/goal clear").
    let command: String
    /// What gets inserted into the composer when the entry is chosen.
    let insertion: String
    /// Menu title, including the argument placeholder when there is one.
    let title: String
    let detail: String
    let symbol: String

    var id: String { command }

    /// True when choosing the entry only fills a template and waits for the
    /// user to type the argument (currently only /goal).
    var needsArgument: Bool { insertion.hasSuffix(" ") }
}

/// The slash commands the composer understands. Kept in Core so the pure
/// matching rules can be unit tested without launching the app.
enum SlashCommandCatalog {
    static let all: [SlashCommand] = [
        SlashCommand(
            command: "/plan",
            insertion: "/plan",
            title: "/plan [任务]",
            detail: "进入只读计划模式，先出方案经确认后再执行",
            symbol: "map"
        ),
        SlashCommand(
            command: "/plan off",
            insertion: "/plan off",
            title: "/plan off",
            detail: "退出计划模式，恢复正常执行",
            symbol: "xmark.circle"
        ),
        SlashCommand(
            command: "/goal",
            insertion: "/goal ",
            title: "/goal <完成条件>",
            detail: "设定目标，由独立评估器判断是否完成",
            symbol: "target"
        ),
        SlashCommand(
            command: "/goal clear",
            insertion: "/goal clear",
            title: "/goal clear",
            detail: "清除当前目标",
            symbol: "xmark.circle"
        ),
        SlashCommand(
            command: "/compact",
            insertion: "/compact",
            title: "/compact",
            detail: "立即压缩上下文，保留摘要",
            symbol: "rectangle.compress.vertical"
        ),
        SlashCommand(
            command: "/rewind",
            insertion: "/rewind",
            title: "/rewind",
            detail: "回滚当前会话最近一次文件改动检查点",
            symbol: "arrow.uturn.backward.circle"
        ),
        SlashCommand(
            command: "/clear",
            insertion: "/clear",
            title: "/clear",
            detail: "清空当前会话的全部消息",
            symbol: "trash"
        ),
    ]

    /// The command token currently being typed: a leading "/" with no
    /// whitespace yet. Returns nil for ordinary text, paths like "cd /tmp",
    /// and once the user starts typing arguments ("/goal ship it").
    static func query(in text: String) -> String? {
        guard text.hasPrefix("/") else { return nil }
        guard !text.contains(where: { $0.isWhitespace }) else { return nil }
        return text
    }

    /// Entries whose command starts with the token in `text`.
    /// A bare "/" matches every command.
    static func matches(for text: String) -> [SlashCommand] {
        guard let query = query(in: text) else { return [] }
        let needle = query.lowercased()
        return all.filter { $0.command.lowercased().hasPrefix(needle) }
    }
}
