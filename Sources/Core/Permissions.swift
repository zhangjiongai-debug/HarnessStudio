import Foundation

enum PermissionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case ask, autoApprove, readOnly
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .ask: return "危险操作需审批"
        case .autoApprove: return "全部自动批准"
        case .readOnly: return "只读（禁止修改）"
        }
    }

    /// One-line explanation for the composer approval menu.
    var menuDetail: String {
        switch self {
        case .ask: return "沙箱内常规命令自动执行；脱离沙箱、越界读写与风险操作需批准"
        case .autoApprove: return "自动批准文件修改与脱离沙箱请求（仍拦截明确禁止的操作）"
        case .readOnly: return "禁止修改文件和执行有副作用的操作"
        }
    }

    var menuSymbol: String {
        switch self {
        case .ask: return "hand.raised"
        case .autoApprove: return "exclamationmark.circle"
        case .readOnly: return "eye"
        }
    }

    /// Cautious → balanced → unrestricted, matching the composer menu.
    static var menuOrder: [PermissionMode] { [.readOnly, .ask, .autoApprove] }
}

enum PermissionDecision: Equatable {
    case allow
    case deny(String)
    case ask(String)
}

enum ApprovalAnswer: Equatable {
    case allowOnce
    case allowAlways
    case allowCommandPrefix(String)
    case deny
}

enum ApprovalScope {
    /// Whether an approval request is shown in a session's approval view: the session's own requests, plus requests
    /// from the same workspace that belong to no known session (teammates, isolated scheduled runs).
    static func belongs(requestSession: UUID?, requestWorkspace: String, to sessionID: UUID, sessionWorkspace: String, knownSessions: Set<UUID>) -> Bool {
        if requestSession == sessionID { return true }
        guard WorkspaceRegistry.normalize(requestWorkspace) == WorkspaceRegistry.normalize(sessionWorkspace) else { return false }
        return requestSession.map { !knownSessions.contains($0) } ?? true
    }
}

struct ApprovalRequest: Identifiable {
    let id = UUID()
    var agentName: String
    var toolName: String
    var input: JSONValue
    var reason: String
    var sessionID: UUID? = nil
    var workspacePath: String = ""
    var date = Date()
}

/// Antigravity-style command prefix matcher for "Always Allow" generalizations and custom allow/deny rules.
/// Only simple, single-command shapes without shell chaining, subshells, variable expansion, or arbitrary redirects
/// qualify for prefix auto-approval, whereas deny prefixes inspect every chained segment so they cannot be bypassed.
enum CommandPrefixMatcher {
    private static let subcommandBinaries: Set<String> = [
        "git", "gh", "npm", "npx", "pnpm", "yarn", "bun", "cargo", "rustup",
        "swift", "go", "pip", "pip3", "uv", "poetry", "conda", "brew",
        "docker", "kubectl", "helm", "terraform", "pod", "bundle", "gem",
        "composer", "mvn", "gradle", "dotnet", "az", "gcloud", "aws", "lark-cli",
    ]

    private static let singleVerbBinaries: Set<String> = [
        "curl", "wget", "xcodebuild", "xcrun", "lipo", "codesign", "make", "cmake",
        "ninja", "pytest", "jest", "vitest", "eslint", "tsc", "prettier", "ruff",
        "mypy", "ping", "dig", "nslookup", "lsof", "ps", "open",
    ]

    private static let wrapperOrUnsafeBinaries: Set<String> = [
        "env", "sudo", "su", "eval", "exec", "xargs", "timeout", "nohup",
        "sh", "bash", "zsh", "dash", "ksh", "fish", "osascript",
        "rm", "rmdir", "del", "mv", "dd", "mkfs", "chmod", "chown", "chflags",
        "kill", "killall", "pkill", "crontab", "launchctl", "shutdown", "reboot", "find",
    ]

    static func normalizePrefix(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips benign fd duplications (`2>&1`) and `/dev/null` sinks before inspecting metacharacters.
    private static func stripBenignRedirects(_ command: String) -> String {
        command
            .replacingOccurrences(of: #"\b\d*>\s*/dev/null\b"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\b\d*>&\d+\b"#, with: " ", options: .regularExpression)
    }

    static func isAutoApprovableShape(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n"), !trimmed.contains("\r") else { return false }
        let cleaned = stripBenignRedirects(trimmed)
        // Reject chaining, pipes, backgrounding, subshells, substitutions, variable expansions, and file redirects.
        let forbidden = [";", "|", "&", "`", "$(", "${", "<(", ">(", ">", "<"]
        if forbidden.contains(where: { cleaned.contains($0) }) { return false }
        if cleaned.range(of: #"\$[A-Za-z0-9_*@#?!-]"#, options: .regularExpression) != nil { return false }
        let normalized = normalizePrefix(cleaned)
        guard let first = normalized.split(separator: " ").first.map(String.init), !first.isEmpty else { return false }
        if first.contains("/") { return false } // Disallow `./script` or `/tmp/custom-bin` from matching bare prefixes
        if ["env", "sudo", "su", "eval", "exec", "xargs", "timeout", "nohup", "sh", "bash", "zsh", "dash", "ksh", "osascript"].contains(first.lowercased()) {
            return false
        }
        return true
    }

    static func matchesAllowedPrefix(_ command: String, prefix rawPrefix: String) -> Bool {
        let prefix = normalizePrefix(rawPrefix)
        guard !prefix.isEmpty, isAutoApprovableShape(command) else { return false }
        let normalized = normalizePrefix(stripBenignRedirects(command))
        return normalized == prefix || normalized.hasPrefix(prefix + " ")
    }

    /// Deny rules apply across every segment of compound commands and strip leading standard binary paths / `env`,
    /// guaranteeing strict **Deny > Ask > Allow** precedence.
    static func matchesDeniedPrefix(_ command: String, prefix rawPrefix: String) -> Bool {
        let prefix = normalizePrefix(rawPrefix).lowercased()
        guard !prefix.isEmpty else { return false }
        let segments = command.components(separatedBy: CharacterSet(charactersIn: ";&|\n\r()`"))
        for rawSeg in segments {
            var tokens = normalizePrefix(rawSeg).split(separator: " ").map(String.init)
            while let first = tokens.first {
                let lower = (first as NSString).lastPathComponent.lowercased()
                if lower == "env" || first.contains("=") {
                    tokens.removeFirst()
                    continue
                }
                tokens[0] = lower
                break
            }
            guard !tokens.isEmpty else { continue }
            let joined = tokens.joined(separator: " ").lowercased()
            if joined == prefix || joined.hasPrefix(prefix + " ") {
                return true
            }
        }
        return false
    }

    /// Computes a safe, generalizable command prefix (e.g. `"git push"`, `"npm install"`, `"curl"`) for the
    /// approval card's "Always Allow Prefix" button, or `nil` when the command uses shell constructs or unsafe verbs.
    static func suggestedPrefix(for command: String) -> String? {
        guard isAutoApprovableShape(command) else { return nil }
        let tokens = normalizePrefix(stripBenignRedirects(command)).split(separator: " ").map(String.init)
        guard let bin = tokens.first, !bin.isEmpty else { return nil }
        let lower = bin.lowercased()
        if wrapperOrUnsafeBinaries.contains(lower) { return nil }
        if (lower == "python" || lower == "python3"), tokens.count >= 3, tokens[1] == "-m", !tokens[2].hasPrefix("-") {
            return "\(bin) -m \(tokens[2])"
        }
        if subcommandBinaries.contains(lower) {
            guard tokens.count >= 2, !tokens[1].hasPrefix("-") else { return nil }
            return "\(bin) \(tokens[1])"
        }
        if singleVerbBinaries.contains(lower) {
            return bin
        }
        return nil
    }
}

/// s03: unified Antigravity-style permission engine — strict precedence **Deny > Ask > Allow**
/// combined with Terminal Sandbox (`bypass_sandbox`) gating and command prefix rules.
struct PermissionPolicy {
    var workspace: URL
    var mode: PermissionMode = .ask
    var sandboxEnabled: Bool = true
    var alwaysAllowed: Set<String> = []
    var allowedCommandPrefixes: [String] = []
    var deniedCommandPrefixes: [String] = []
    var allowedWritePaths: [String] = []

    static let denyList = ["rm -rf /", "rm -rf ~", "sudo ", "shutdown", "reboot", "mkfs", "dd if=", "> /dev/sda", ":(){ :|:& };:"]
    static let destructiveFragments = [
        "rm ", "> /etc/", "chmod 777", "git push --force", "git push -f",
        "git reset --hard", "git clean -f", "git checkout -- ", "git branch -D",
    ]
    static let destructivePatterns = [
        #"(?i)(?:^|[;&|()\n])\s*(?:rm|del|rmdir|mv|chmod|chown|chflags|kill|killall|pkill|crontab|launchctl|osascript|eval)(?=\s|$|[;&|()])"#,
        #"(?i)\|\s*(?:env\s+)?(?:/usr/bin/|/bin/)?(?:sh|bash|zsh|dash|ksh|python\d*|ruby|perl|osascript)(?=\s|$|[;&|()])"#,
        #"(?i)\bgit\s+(?:push\b[^\n;&|]*\s(?:-f|--force|--force-with-lease)|clean\s+-[a-z]*f|reset\s+--hard|restore\s+\.)\b"#,
        #"(?i)\bfind\b[^\n]*\s-delete\b"#,
        #"(?i)(?:^|[^0-9&])>{1,2}\s*(?:~(?:/|$)|\$HOME\b|/(?!dev/null\b|tmp/)[^\s;&|]+)"#,
    ]
    static let pathTools: Set<String> = ["read_file", "read_image", "write_file", "edit_file", "grep"]
    static let readOnlyTools: Set<String> = ["read_file", "read_image", "glob", "grep", "web_fetch", "list_tasks", "get_task", "load_skill", "todo_write", "list_crons",
                                             "list_teammates", "check_background", "compact", "task", "memory_search", "goal_status"]

    static func checkDenyList(_ command: String) -> String? {
        let c = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.range(of: #"(?i)(?:^|[;&|()\n`])\s*sudo(?=\s|$)"#, options: .regularExpression) != nil {
            return "命中禁止列表：'sudo'"
        }
        if c.range(of: #"(?i)(?:^|[;&|()\n])\s*rm\s+-(?:rf|fr|r\s+-f|-recursive\s+-f)\s+(?:/(?:\*|\s|$|;)|~(?:/|\*|\s|$|;)|\$HOME(?:/|\*|\s|$|;))"#, options: .regularExpression) != nil {
            return "命中禁止列表：'rm -rf / 或 ~'"
        }
        for p in denyList where p != "sudo " {
            if p == "rm -rf /" {
                // Block the root itself, not every absolute path.
                if let r = c.range(of: "rm -rf /") {
                    let rest = c[r.upperBound...]
                    if rest.isEmpty || rest.first == " " || rest.first == "*" || rest.first == ";" { return "命中禁止列表：'rm -rf /'" }
                }
                continue
            }
            if c.contains(p) { return "命中禁止列表：'\(p.trimmingCharacters(in: .whitespaces))'" }
        }
        return nil
    }

    static func isDestructive(_ command: String) -> Bool {
        for pat in destructivePatterns where command.range(of: pat, options: .regularExpression) != nil {
            return true
        }
        return destructiveFragments.contains { command.contains($0) }
    }

    func evaluate(tool: String, input: JSONValue, cwd: URL, mutating: Bool) -> PermissionDecision {
        // Gate 1 (Deny): hard deny list + user-configured denied command prefixes + read-only mode.
        // Precedence is strictly Deny > Ask > Allow (never overridden by allowlists or autoApprove).
        if tool == "bash" || tool == "background_run" {
            let cmd = input["command"]?.stringValue ?? ""
            if let reason = Self.checkDenyList(cmd) { return .deny(reason) }
            if let blockedPrefix = deniedCommandPrefixes.first(where: { CommandPrefixMatcher.matchesDeniedPrefix(cmd, prefix: $0) }) {
                return .deny("命中禁止命令规则：'\(CommandPrefixMatcher.normalizePrefix(blockedPrefix))'")
            }
            if mode == .readOnly && !InvestigationStallTracker.isReadOnlyShell(cmd) {
                return .deny("只读模式下禁止执行有副作用的命令")
            }
        }
        if mode == .readOnly && mutating && !Self.readOnlyTools.contains(tool) && tool != "bash" {
            return .deny("只读模式下禁止调用 \(tool)")
        }

        // Gate 2 (Rule & Sandbox evaluation):
        var reason: String?
        if Self.pathTools.contains(tool), let raw = input["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let url = PathTools.resolve(raw, cwd: cwd)
            let inExtraRoots = allowedWritePaths.contains { rawRoot in
                let trimmed = rawRoot.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return false }
                let rootURL = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL
                return PathTools.isInside(url, root: rootURL)
            }
            if !PathTools.isInside(url, root: workspace) && !PathTools.isInside(url, root: cwd) && !inExtraRoots {
                reason = (tool == "read_file" || tool == "read_image" || tool == "grep") ? "读取工作区之外的文件" : "写入工作区之外的文件"
            }
        }
        if tool == "bash" || tool == "background_run" {
            let cmd = input["command"]?.stringValue ?? ""
            let bypassSandbox = input["bypass_sandbox"]?.boolValue ?? false
            let destructive = Self.isDestructive(cmd)
            let matchedAllowPrefix = !destructive && allowedCommandPrefixes.contains {
                CommandPrefixMatcher.matchesAllowedPrefix(cmd, prefix: $0)
            }
            if destructive {
                reason = (bypassSandbox && sandboxEnabled) ? "请求脱离沙箱执行风险命令" : "可能有破坏性的命令"
            } else if bypassSandbox && sandboxEnabled && !matchedAllowPrefix {
                reason = "请求脱离沙箱运行（允许联网或访问工作区外路径）"
            }
            if matchedAllowPrefix && !destructive {
                reason = nil
            }
        }
        if tool.hasPrefix("mcp__") && reason == nil && !alwaysAllowed.contains(tool) {
            reason = "首次调用外部 MCP 工具"
        }
        guard let reason else { return .allow }
        if alwaysAllowed.contains(tool) && !tool.hasPrefix("bash") && tool != "background_run" { return .allow }

        // Gate 3: approval (or auto-approve / Turbo preset).
        if mode == .autoApprove { return .allow }
        return .ask(reason)
    }
}

// MARK: - s04 Hooks

enum HookEvent: String, CaseIterable { case userPromptSubmit = "UserPromptSubmit", preToolUse = "PreToolUse", postToolUse = "PostToolUse", stop = "Stop" }

struct ToolCallInfo {
    var id: String
    var name: String
    var input: JSONValue
    var agentName: String
    var cwd: URL
    var sessionID: UUID? = nil
}

enum PreToolOutcome: Equatable { case proceed, block(String), modify(JSONValue) }
enum PromptOutcome: Equatable { case inject(String), block(String) }

@MainActor
final class HookBus {
    typealias PromptHook = @MainActor (String) async -> PromptOutcome?
    typealias PreHook = @MainActor (ToolCallInfo) async -> PreToolOutcome
    typealias PostHook = @MainActor (ToolCallInfo, String) async -> String
    typealias StopHook = @MainActor ([ChatMessage], String) async -> String?

    private(set) var promptHooks: [(String, PromptHook)] = []
    private(set) var preHooks: [(String, PreHook)] = []
    private(set) var postHooks: [(String, PostHook)] = []
    private(set) var stopHooks: [(String, StopHook)] = []

    /// Simple form: return text to inject as extra context.
    func onPrompt(_ name: String, _ h: @escaping @MainActor (String) -> String?) {
        promptHooks.append((name, { text in h(text).map { PromptOutcome.inject($0) } }))
    }
    /// Full form: may inject context or block the prompt.
    func onPromptGate(_ name: String, _ h: @escaping PromptHook) { promptHooks.append((name, h)) }
    func onPreToolUse(_ name: String, _ h: @escaping PreHook) { preHooks.append((name, h)) }
    func onPostToolUse(_ name: String, _ h: @escaping PostHook) { postHooks.append((name, h)) }
    /// Stop hooks receive the messages and the agent name; returning text forces the loop to continue.
    func onStop(_ name: String, _ h: @escaping StopHook) { stopHooks.append((name, h)) }

    var registeredNames: [(HookEvent, String)] {
        promptHooks.map { (.userPromptSubmit, $0.0) } + preHooks.map { (.preToolUse, $0.0) } +
        postHooks.map { (.postToolUse, $0.0) } + stopHooks.map { (.stop, $0.0) }
    }

    /// Returns extra context blocks; throws `PromptBlocked` when a hook rejects the prompt.
    func runPrompt(_ text: String) async throws -> [String] {
        var extras: [String] = []
        for (_, h) in promptHooks {
            switch await h(text) {
            case .inject(let t)?: extras.append(t)
            case .block(let r)?: throw PromptBlocked(reason: r)
            case nil: break
            }
        }
        return extras
    }

    /// Runs hooks in order. A block stops the chain; `.modify` rewrites the input seen by later hooks and the tool.
    func runPre(_ call: ToolCallInfo) async -> PreToolOutcome {
        var current = call
        var changed = false
        for (_, h) in preHooks {
            switch await h(current) {
            case .block(let r): return .block(r)
            case .modify(let v): current.input = v; changed = true
            case .proceed: break
            }
        }
        return changed ? .modify(current.input) : .proceed
    }

    func runPost(_ call: ToolCallInfo, output: String) async -> String {
        var acc = output
        for (_, h) in postHooks { acc = await h(call, acc) }
        return acc
    }

    func runStop(_ messages: [ChatMessage], agent: String) async -> String? {
        for (_, h) in stopHooks {
            if let force = await h(messages, agent) { return force }
        }
        return nil
    }
}

// MARK: - s05 Todo planning

struct TodoItem: Codable, Equatable, Identifiable {
    var id = UUID()
    var content: String
    var status: String // pending | in_progress | completed
}

@MainActor
final class TodoManager {
    private(set) var items: [TodoItem] = []
    var onChange: (([TodoItem]) -> Void)?

    func update(_ value: JSONValue) throws -> String {
        var v = value
        if case .string(let s) = value { guard let parsed = JSONValue.parse(s) else { throw ToolError("todos must be a list or JSON array string") }; v = parsed }
        guard let list = v.arrayValue else { throw ToolError("todos must be a list") }
        if list.count > 20 { throw ToolError("Max 20 todos allowed") }
        var validated: [TodoItem] = []
        var inProgress = 0
        for (i, t) in list.enumerated() {
            guard t.objectValue != nil else { throw ToolError("todos[\(i)] must be an object") }
            let content = (t["content"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let status = (t["status"]?.stringValue ?? "pending").lowercased()
            if content.isEmpty { throw ToolError("todos[\(i)] requires content") }
            guard ["pending", "in_progress", "completed"].contains(status) else { throw ToolError("todos[\(i)] has invalid status '\(status)'") }
            if status == "in_progress" { inProgress += 1 }
            validated.append(TodoItem(content: content, status: status))
        }
        if inProgress > 1 { throw ToolError("Only one todo can be in_progress at a time") }
        items = validated
        onChange?(items)
        return render()
    }

    func set(_ items: [TodoItem]) { self.items = items; onChange?(items) }

    func render() -> String {
        if items.isEmpty { return "No todos." }
        var lines = items.map { t -> String in
            let m = t.status == "completed" ? "[x]" : t.status == "in_progress" ? "[>]" : "[ ]"
            return "\(m) \(t.content)"
        }
        let done = items.filter { $0.status == "completed" }.count
        lines.append("\n(\(done)/\(items.count) completed)")
        return lines.joined(separator: "\n")
    }

    func completeAllOpen() {
        guard hasOpenItems else { return }
        for i in items.indices where items[i].status != "completed" {
            items[i].status = "completed"
        }
        onChange?(items)
    }

    var hasOpenItems: Bool { items.contains { $0.status != "completed" } }
}

// MARK: - s07 Skills

struct SkillInfo: Identifiable, Equatable {
    var id: String { name }
    var name: String
    var description: String
    var content: String
    var path: String
}

enum Frontmatter {
    /// Minimal YAML frontmatter reader (`key: value` lines).
    static func parse(_ text: String) -> ([String: String], String) {
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return ([:], text) }
        guard let close = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else { return ([:], text) }
        var meta: [String: String] = [:]
        for line in lines[1..<close] {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
            if !key.isEmpty { meta[key] = value }
        }
        let body = lines[(close + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (meta, body)
    }

    static func render(_ meta: [(String, String)], body: String) -> String {
        let header = meta.map { k, v in
            let needsQuote = v.contains(":") || v.contains("#") || v.hasPrefix(" ") || v.contains("\n")
            let clean = v.replacingOccurrences(of: "\n", with: " ")
            return "\(k): " + (needsQuote ? "\"\(clean.replacingOccurrences(of: "\"", with: "'"))\"" : clean)
        }.joined(separator: "\n")
        return "---\n\(header)\n---\n\n\(body.trimmingCharacters(in: .whitespacesAndNewlines))\n"
    }
}

@MainActor
final class SkillLoader {
    var directories: [URL]
    private(set) var skills: [String: SkillInfo] = [:]
    private(set) var names: [String] = []

    init(directories: [URL]) { self.directories = directories; scan() }

    func scan() {
        skills = [:]; names = []
        let fm = FileManager.default
        for dir in directories {
            guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let manifest = entry.appendingPathComponent("SKILL.md")
                guard let content = try? String(contentsOf: manifest, encoding: .utf8) else { continue }
                let (meta, body) = Frontmatter.parse(content)
                let name = (meta["name"]?.isEmpty == false ? meta["name"]! : entry.lastPathComponent)
                var desc = meta["description"] ?? ""
                if desc.isEmpty { desc = body.components(separatedBy: "\n").first ?? "" }
                desc = desc.replacingOccurrences(of: "#", with: "").trimmingCharacters(in: .whitespaces)
                if skills[name] == nil { names.append(name) }
                skills[name] = SkillInfo(name: name, description: desc, content: content, path: manifest.path)
            }
        }
    }

    var all: [SkillInfo] { names.compactMap { skills[$0] } }

    func catalog() -> String {
        if skills.isEmpty { return "(no skills found)" }
        return all.map { "- \($0.name): \($0.description)" }.joined(separator: "\n")
    }

    func load(_ name: String) -> String {
        if let s = skills[name] { return s.content }
        return "Error: Unknown skill '\(name)'. Available: \(names.isEmpty ? "none" : names.joined(separator: ", "))"
    }
}
