import Foundation
import Combine

// MARK: - Profiles (agents/*.md)

/// A reusable subagent definition: Markdown with YAML-ish frontmatter; the body is the system prompt.
///
///     ---
///     name: reviewer
///     description: Reviews diffs for bugs
///     tools: [read_file, grep, glob, bash]
///     model: light            # light | main
///     max_turns: 20
///     readonly: true
///     mcp: false              # expose MCP tools (default: !readonly)
///     browser: false          # expose browser_* tools (default false)
///     ---
///     You are a meticulous reviewer...
struct SubagentProfile: Equatable {
    var name: String
    var description: String = ""
    var tools: [String]? = nil
    var model: String? = nil
    var maxTurns: Int? = nil
    var readonly: Bool = false
    var mcp: Bool? = nil
    var browser: Bool? = nil
    var prompt: String = ""
    var path: String = ""

    static func isValidName(_ n: String) -> Bool {
        n.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#, options: .regularExpression) != nil
    }

    private static func unquote(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.count >= 2, let f = t.first, let l = t.last, (f == "\"" && l == "\"") || (f == "'" && l == "'") {
            t = String(t.dropFirst().dropLast())
        }
        return t
    }

    private static func list(_ s: String) -> [String] {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("[") && t.hasSuffix("]") { t = String(t.dropFirst().dropLast()) }
        return t.split(separator: ",").map { unquote(String($0)) }.filter { !$0.isEmpty }
    }

    private static func bool(_ s: String?) -> Bool? {
        guard let s = s?.lowercased() else { return nil }
        if ["true", "yes", "1", "on"].contains(s) { return true }
        if ["false", "no", "0", "off"].contains(s) { return false }
        return nil
    }

    static func normalizeModel(_ s: String?) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespaces).lowercased(), !s.isEmpty else { return nil }
        if ["light", "lightweight", "fast", "small", "cheap"].contains(s) { return "light" }
        if ["main", "default", "strong", "inherit"].contains(s) { return "main" }
        return nil
    }

    static func parse(_ text: String, fallbackName: String, path: String = "") -> SubagentProfile? {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var fields: [String: String] = [:]
        var body = text
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
           let end = lines.indices.dropFirst().first(where: { lines[$0].trimmingCharacters(in: .whitespaces) == "---" }) {
            var listKey: String? = nil
            for raw in lines[1..<end] {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("#") { continue }
                if line.hasPrefix("- "), let k = listKey {
                    let item = unquote(String(line.dropFirst(2)))
                    let prev = fields[k] ?? ""
                    fields[k] = prev.isEmpty ? item : prev + "," + item
                    continue
                }
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "-", with: "_")
                var value = String(line[line.index(after: colon)...])
                if let hash = value.range(of: " #") { value = String(value[..<hash.lowerBound]) }
                value = unquote(value)
                fields[key] = value
                listKey = value.isEmpty ? key : nil
            }
            body = lines[(end + 1)...].joined(separator: "\n")
        }
        let declared = fields["name"].map { unquote($0) } ?? ""
        let name = isValidName(declared) ? declared : fallbackName
        guard isValidName(name) else { return nil }
        var p = SubagentProfile(name: name)
        p.description = fields["description"] ?? ""
        if let t = fields["tools"] { let l = list(t); if !l.isEmpty { p.tools = l } }
        p.model = normalizeModel(fields["model"])
        if let m = fields["max_turns"] ?? fields["maxturns"], let n = Int(m) { p.maxTurns = n }
        p.readonly = bool(fields["readonly"] ?? fields["read_only"]) ?? (fields["mode"]?.lowercased() == "readonly")
        p.mcp = bool(fields["mcp"])
        p.browser = bool(fields["browser"])
        p.prompt = body.trimmingCharacters(in: .whitespacesAndNewlines)
        p.path = path
        return p
    }
}

enum SubagentProfileLoader {
    /// Earlier directories win on name clashes (workspace before global).
    static func load(directories: [URL]) -> [SubagentProfile] {
        var seen = Set<String>()
        var out: [SubagentProfile] = []
        for dir in directories {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where f.pathExtension.lowercased() == "md" {
                guard let text = try? String(contentsOf: f, encoding: .utf8),
                      let p = SubagentProfile.parse(text, fallbackName: f.deletingPathExtension().lastPathComponent, path: f.path),
                      seen.insert(p.name.lowercased()).inserted else { continue }
                out.append(p)
            }
        }
        return out
    }
}

// MARK: - Live handle

struct SubagentStep: Identifiable, Equatable {
    var id: String
    var title: String
    var detail: String = ""
    var status: String = "running"   // running | done | error
    var output: String = ""
}

/// Observable state of one subagent (built-in runner or external ACP session), for the task card and tools.
@MainActor
final class SubagentHandle: ObservableObject, Identifiable {
    enum Kind: String { case builtin, acp }
    let id: String
    let name: String
    let kind: Kind
    let mode: String
    let model: String
    let profile: String?
    let parentSessionID: UUID?
    @Published var title: String
    @Published var status = "running"     // running | completed | failed | cancelled | timeout
    @Published var steps: [SubagentStep] = []
    @Published var turn = 0
    @Published var maxTurns = 0
    @Published var usage = TokenUsage()
    @Published var result: String?
    @Published var liveText = ""
    @Published var notices: [String] = []
    /// Text transcript for external agents (messages, thoughts, plans).
    @Published var transcript: [String] = []
    @Published var finishedAt: Date?
    let startedAt = Date()
    var toolUseIDs: [String] = []
    var timeoutSeconds = 900
    var timedOut = false
    var background = false
    var worktree: URL?
    var runner: AgentRunner?
    var task: Task<String, Error>?
    /// Custom cancel (ACP: session/cancel then kill); nil cancels the task.
    var cancelAction: (() -> Void)?
    var acpAgent: String?
    var acpSessionID: String?

    init(id: String, name: String, kind: Kind, title: String, mode: String, model: String, profile: String?, parentSessionID: UUID?) {
        self.id = id
        self.name = name
        self.kind = kind
        self.title = title
        self.mode = mode
        self.model = model
        self.profile = profile
        self.parentSessionID = parentSessionID
    }

    var isRunning: Bool { status == "running" }

    func requestCancel() {
        guard isRunning else { return }
        if let cancelAction { cancelAction() } else { task?.cancel() }
    }

    func addStep(_ step: SubagentStep) {
        steps.append(step)
        if steps.count > 300 { steps.removeFirst(steps.count - 300) }
    }

    func updateStep(_ id: String, status: String? = nil, title: String? = nil, output: String? = nil) {
        guard let i = steps.lastIndex(where: { $0.id == id }) else { return }
        if let status { steps[i].status = status }
        if let title, !title.isEmpty { steps[i].title = title }
        if let output { steps[i].output = String(output.prefix(2000)) }
    }

    var statusLabel: String {
        switch status {
        case "running": return "运行中"
        case "completed": return "已完成"
        case "cancelled": return "已取消"
        case "timeout": return "已超时"
        default: return "失败"
        }
    }

    static func newID() -> String { "agent_" + String(format: "%08x", UInt32.random(in: 0...UInt32.max)) }
}

struct SubagentRequest {
    var prompt: String
    var description: String? = nil
    var mode: String? = nil
    var model: String? = nil
    var agent: String? = nil
    var agentID: String? = nil
    var background = false
    var maxTurns: Int? = nil
    var timeoutSeconds: Int? = nil
    var tokenBudget: Int? = nil
    var worktree: String? = nil
    var sessionID: String? = nil

    init(prompt: String) { self.prompt = prompt }

    init(input: JSONValue) {
        func str(_ k: String) -> String? {
            guard let v = input[k]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
            return v
        }
        func int(_ k: String) -> Int? {
            if let d = input[k]?.doubleValue { return Int(d) }
            return str(k).flatMap { Int($0) }
        }
        prompt = input["prompt"]?.stringValue ?? ""
        description = str("description")
        mode = str("mode")
        model = str("model")
        agent = str("agent")
        agentID = str("agent_id")
        background = input["run_in_background"]?.boolValue ?? false
        maxTurns = int("max_turns")
        timeoutSeconds = int("timeout_seconds")
        tokenBudget = int("token_budget")
        worktree = str("worktree")
        sessionID = str("session_id")
    }
}

// MARK: - Harness integration

extension Harness {
    static let subagentWriteTools: [String] = ["bash", "read_file", "read_image", "write_file", "edit_file", "glob", "grep", "web_fetch", "load_skill", "check_background"]
    static let subagentReadTools: [String] = ["bash", "read_file", "read_image", "glob", "grep", "web_fetch", "load_skill"]

    var subagentProfiles: [SubagentProfile] { chatOnly ? [] : SubagentProfileLoader.load(directories: agentDirectories) }

    func subagentProfile(named n: String) -> SubagentProfile? {
        subagentProfiles.first { $0.name.lowercased() == n.lowercased() }
    }

    var allSubagents: [SubagentHandle] { subagentOrder.compactMap { subagentHandles[$0] } }

    func subagent(forToolUse id: String) -> SubagentHandle? {
        allSubagents.last { $0.toolUseIDs.contains(id) }
    }

    func registerSubagent(_ h: SubagentHandle) {
        subagentHandles[h.id] = h
        subagentOrder.removeAll { $0 == h.id }
        subagentOrder.append(h.id)
        // Keep the 60 most recent; never drop running ones.
        while subagentOrder.count > 60, let victim = subagentOrder.first(where: { subagentHandles[$0]?.isRunning == false }) {
            subagentOrder.removeAll { $0 == victim }
            subagentHandles[victim] = nil
        }
        onStateChange?()
    }

    private func ownsSubagent(_ h: SubagentHandle, parent: ToolContext) -> Bool {
        let root = parent.rootSessionID ?? parent.sessionID
        return h.parentSessionID == nil || root == nil || h.parentSessionID == root
    }

    func cancelSubagent(_ id: String, parent: ToolContext? = nil) -> String {
        guard let h = subagentHandles[id] else { return "Error: unknown agent_id \(id)" }
        if let parent, !ownsSubagent(h, parent: parent) { return "Error: agent_id \(id) belongs to another session" }
        guard h.isRunning else { return "Subagent \(id) is not running (status: \(h.status))." }
        h.requestCancel()
        log(h.name, "已请求取消")
        return "Cancellation requested for \(id) (\(h.name))."
    }

    func describeSubagents(_ id: String?, parent: ToolContext) -> String {
        let list = allSubagents.filter { ownsSubagent($0, parent: parent) && (id == nil || $0.id == id) }
        if list.isEmpty { return id.map { "Error: unknown agent_id \($0)" } ?? "No subagents in this session." }
        return list.map { h in
            var line = "[\(h.id)] \(h.name) \(h.status) · \(h.mode) · turn \(h.turn)\(h.maxTurns > 0 ? "/\(h.maxTurns)" : "") · tokens \(h.usage.total) — \(h.title)"
            if let wt = h.worktree { line += "\n  worktree: \(wt.path)" }
            if let sid = h.acpSessionID { line += "\n  session_id: \(sid)" }
            if id != nil {
                for s in h.steps.suffix(8) { line += "\n  · [\(s.status)] \(s.title) \(s.detail)" }
            }
            if let r = h.result { line += "\n  result: \(r.prefix(id == nil ? 200 : 2000))" }
            return line
        }.joined(separator: "\n")
    }

    static func stepSummary(_ tool: String, _ input: JSONValue) -> String {
        for k in ["description", "command", "path", "pattern", "url", "query", "name", "prompt"] {
            if let v = input[k]?.stringValue, !v.isEmpty { return String(v.replacingOccurrences(of: "\n", with: " ").prefix(120)) }
        }
        return ""
    }

    /// Backwards-compatible entry point.
    func runSubagent(prompt: String, parent: ToolContext) async throws -> String {
        try await runSubagent(SubagentRequest(prompt: prompt), parent: parent)
    }

    func runSubagent(_ req: SubagentRequest, parent: ToolContext) async throws -> String {
        let prompt = req.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return "Error: prompt is required" }
        if parent.depth > 0 { return "Error: subagents cannot start other subagents" }
        let rootSession = parent.rootSessionID ?? parent.sessionID

        if let agent = req.agent, agent.lowercased().hasPrefix("acp:") {
            var a = ACPDelegateRequest(agent: String(agent.dropFirst(4)), prompt: prompt)
            a.sessionID = req.sessionID
            a.title = req.description
            a.worktree = req.worktree
            a.background = req.background
            a.mode = (req.mode.map { ["readonly", "read_only", "read-only", "write"].contains($0.lowercased()) } ?? true) ? nil : req.mode
            return try await acp.delegate(a, parent: parent)
        }

        // Resume an existing subagent with its full context.
        if let rid = req.agentID {
            guard let h = subagentHandles[rid], let runner = h.runner else {
                return "Error: unknown agent_id '\(rid)' (subagents are kept in memory for the current app session only)"
            }
            guard ownsSubagent(h, parent: parent) else { return "Error: agent_id \(rid) belongs to another session" }
            guard !h.isRunning else { return "Error: subagent \(rid) is still running; wait for it or cancel_subagent first" }
            h.status = "running"
            h.result = nil
            h.finishedAt = nil
            h.timedOut = false
            h.turn = 0
            if let t = parent.toolUseID { h.toolUseIDs.append(t) }
            if let d = req.description { h.title = d }
            if let m = req.maxTurns { runner.config.maxTurns = min(max(m, 1), 200); h.maxTurns = runner.config.maxTurns }
            if let t = req.timeoutSeconds { h.timeoutSeconds = min(max(t, 30), 7200) }
            if let b = req.tokenBudget { runner.config.tokenBudget = runner.usage.total + max(1000, b) }
            log(h.name, "继续：\(prompt.prefix(80))")
            onStateChange?()
            return try await launchSubagent(h, prompt: prompt, background: req.background, parent: parent)
        }

        var profile: SubagentProfile? = nil
        if let a = req.agent {
            guard let p = subagentProfile(named: a) else {
                let names = subagentProfiles.map(\.name)
                return "Error: unknown subagent profile '\(a)'. Available: \(names.isEmpty ? "(none; add agents/<name>.md)" : names.joined(separator: ", "))"
            }
            profile = p
        }
        let modeArg = req.mode?.lowercased()
        if let m = modeArg, !["readonly", "read_only", "read-only", "write"].contains(m) {
            return "Error: mode must be readonly or write"
        }
        let readOnly = (profile?.readonly ?? false) || (modeArg.map { $0 != "write" } ?? false)
        guard let modelTier = SubagentProfile.normalizeModel(req.model) ?? profile?.model ?? (req.model == nil ? "main" : nil) else {
            return "Error: model must be main or light"
        }
        var tools = Set(profile?.tools ?? (readOnly ? Self.subagentReadTools : Self.subagentWriteTools))
        tools.subtract(["task", "delegate_agent", "spawn_teammate", "subagent_status", "cancel_subagent"])
        if readOnly { tools.subtract(["write_file", "edit_file", "background_run"]) }
        let maxTurns = min(max(req.maxTurns ?? profile?.maxTurns ?? settings.subagentMaxTurns, 1), 200)
        let timeout = min(max(req.timeoutSeconds ?? settings.subagentTimeoutSeconds, 30), 7200)

        subagentCounter += 1
        let id = SubagentHandle.newID()
        var cwd = parent.cwd
        var worktreeURL: URL? = nil
        var worktreeNote = ""
        if let wt = req.worktree, !["false", "no", "none"].contains(wt.lowercased()) {
            let name = ["auto", "true", "yes"].contains(wt.lowercased()) ? "sub-\(id.dropFirst(6))" : wt
            let (url, note) = await team.createIsolatedDirectory(name: name, allowPlainDirectory: false)
            guard let url else { return "Error: cannot create worktree: \(note)" }
            cwd = url
            worktreeURL = url
            worktreeNote = note
        }

        var cfg = RunnerConfig()
        cfg.name = "sub-\(subagentCounter)"
        cfg.role = .subagent
        cfg.maxTurns = maxTurns
        cfg.useMemory = false
        cfg.autoExtractMemory = false
        cfg.stream = false
        cfg.onlyTools = tools
        cfg.readOnly = readOnly
        cfg.allowMCP = profile?.mcp ?? !readOnly
        cfg.allowBrowser = profile?.browser ?? false
        cfg.useLightweightProvider = modelTier == "light"
        cfg.usageCategory = .subagent
        cfg.tokenBudget = req.tokenBudget.map { max(1000, $0) }
        cfg.rootSessionID = rootSession
        cfg.rootAgentName = parent.rootAgentName ?? rootAgent(parent.agentName)
        var extra: [String] = []
        if let p = profile, !p.prompt.isEmpty { extra.append("Agent profile '\(p.name)':\n\(p.prompt)") }
        if readOnly { extra.append("You are a READ-ONLY subagent: do not modify files. bash may only run read-only commands (inspection, search, git status/log/diff).") }
        if worktreeURL != nil { extra.append("You work in an isolated worktree at \(cwd.path) (\(worktreeNote)). Make all changes there and mention the changed files in your summary; the parent reviews and merges them.") }
        cfg.extraSystem = extra.joined(separator: "\n\n")

        let sub = AgentRunner(harness: self, config: cfg)
        sub.planMode = isPlanModeActive(sessionID: rootSession)
        sub.cwdOverride = cwd
        let h = SubagentHandle(id: id, name: cfg.name, kind: .builtin, title: req.description ?? String(prompt.prefix(60)),
                               mode: readOnly ? "readonly" : "write", model: modelTier, profile: profile?.name, parentSessionID: rootSession)
        h.maxTurns = maxTurns
        h.timeoutSeconds = timeout
        h.runner = sub
        h.worktree = worktreeURL
        if let t = parent.toolUseID { h.toolUseIDs.append(t) }
        attachSubagentObserver(h, sub)
        registerSubagent(h)
        log(cfg.name, "启动（\(readOnly ? "只读" : "可写")，\(modelTier == "light" ? "轻量模型" : "主模型")\(profile.map { "，配置 \($0.name)" } ?? "")）：\(h.title.prefix(80))")
        return try await launchSubagent(h, prompt: prompt, background: req.background, parent: parent)
    }

    private func attachSubagentObserver(_ h: SubagentHandle, _ sub: AgentRunner) {
        let name = sub.config.name
        sub.observer = { [weak self, weak h] e in
            guard let self, let h else { return }
            switch e {
            case .toolStarted(let id, let t, let i):
                h.addStep(SubagentStep(id: id, title: t, detail: Self.stepSummary(t, i)))
                self.log(name, "→ \(t) \(i.jsonString().prefix(100))")
            case .toolFinished(let id, let t, let o, let err):
                h.updateStep(id, status: err ? "error" : "done", output: o)
                self.log(name, "\(err ? "✗" : "✓") \(t): \(o.prefix(100))")
            case .roundStarted(let r, _):
                h.turn = r
            case .notice(let n):
                h.notices.append(n)
            case .usage(let u):
                h.usage = u
            case .usageRecorded(let entry):
                self.onSessionUsage?(h.parentSessionID, entry)
            case .messageAppended(let m):
                if m.role == .assistant, !m.text.isEmpty { h.liveText = String(m.text.suffix(600)) }
            default:
                break
            }
        }
    }

    /// Runs (or resumes) the handle's runner in the foreground or as a background job.
    private func launchSubagent(_ h: SubagentHandle, prompt: String, background: Bool, parent: ToolContext) async throws -> String {
        guard let runner = h.runner else { return "Error: subagent \(h.id) has no runner" }
        runner.config.deadline = Date().addingTimeInterval(TimeInterval(h.timeoutSeconds))
        let work = Task<String, Error> { @MainActor in try await runner.run(prompt) }
        return try await superviseSubagent(h, work: work, background: background, parent: parent)
    }

    /// Shared by built-in subagents and ACP delegations: watchdog, foreground/background, final bookkeeping.
    func superviseSubagent(_ h: SubagentHandle, work: Task<String, Error>, background: Bool, parent: ToolContext) async throws -> String {
        h.task = work
        h.background = background
        // Built-in runners check the soft deadline between turns; the watchdog stops a turn that hangs past it.
        let grace = h.kind == .builtin ? 120 : 0
        let limitSeconds = UInt64(max(1, h.timeoutSeconds + grace))
        let watchdog = Task { @MainActor [weak h] in
            try? await Task.sleep(nanoseconds: limitSeconds * 1_000_000_000)
            guard !Task.isCancelled, let h, h.isRunning else { return }
            h.timedOut = true
            h.requestCancel()
        }
        if background {
            let owner = parent.rootAgentName ?? rootAgent(parent.agentName)
            self.background.startExternal(id: h.id, label: "\(h.kind == .acp ? "external agent" : "subagent") \(h.name): \(h.title)",
                                          agentName: owner, sessionID: h.parentSessionID,
                                          onCancel: { [weak h] in h?.requestCancel() })
            Task { @MainActor [weak self] in
                guard let self else { return }
                let text = await self.finishSubagent(h, work: work, watchdog: watchdog)
                self.background.finishExternal(h.id, status: h.status, output: text)
            }
            let follow = h.kind == .acp
                ? "delegate_agent(agent:, session_id: \"\(h.acpSessionID ?? "")\", prompt:)"
                : "task(agent_id: \"\(h.id)\", prompt:)"
            return "Started \(h.name) in the background as \(h.id). The result will arrive automatically in <background-results>; use subagent_status to check progress, cancel_subagent to stop it, and \(follow) to continue it afterwards."
        }
        let text = await withTaskCancellationHandler {
            await self.finishSubagent(h, work: work, watchdog: watchdog)
        } onCancel: {
            Task { @MainActor in h.requestCancel() }
        }
        if Task.isCancelled { throw CancellationError() }
        return text
    }

    private func finishSubagent(_ h: SubagentHandle, work: Task<String, Error>, watchdog: Task<Void, Never>) async -> String {
        defer { watchdog.cancel() }
        do {
            let text = try await work.value
            if h.isRunning { h.status = h.timedOut ? "timeout" : "completed" }
            h.result = text.isEmpty ? "(no summary)" : text
        } catch {
            let partial = h.runner?.messages.last(where: { $0.role == .assistant && !$0.text.isEmpty })?.text ?? h.liveText
            if h.timedOut {
                h.status = "timeout"
                h.result = "Subagent exceeded its time limit (\(h.timeoutSeconds)s) and was stopped." + (partial.isEmpty ? "" : "\nLast progress:\n\(partial.prefix(3000))")
            } else if error is CancellationError || work.isCancelled {
                h.status = "cancelled"
                h.result = "Subagent was cancelled before finishing." + (partial.isEmpty ? "" : "\nLast progress:\n\(partial.prefix(3000))")
            } else {
                h.status = "failed"
                h.result = "Error: \(error.localizedDescription)"
            }
        }
        h.runner?.repairDanglingToolUses()
        h.finishedAt = Date()
        log(h.name, "\(h.statusLabel)（\(h.turn) 轮，\(h.usage.total) tokens）")
        onStateChange?()
        return formatSubagentResult(h)
    }

    func formatSubagentResult(_ h: SubagentHandle) -> String {
        var meta = "agent_id=\(h.id), status=\(h.status)"
        if h.kind == .builtin { meta += ", turns=\(h.turn), tokens=\(h.usage.total)" }
        if let sid = h.acpSessionID { meta += ", session_id=\(sid)" }
        if let wt = h.worktree { meta += ", worktree=\(wt.path)" }
        let body = h.result ?? "(no summary)"
        return body + "\n\n[\(h.kind == .acp ? "external agent" : "subagent") \(meta)]"
    }
}
