import Foundation

// s04 (extended): user-configurable shell hooks.
//
// Config file (JSON, edited in 设置 → 钩子, stored outside the workspace so the model cannot rewrite it):
// {
//   "hooks": {
//     "PreToolUse":       [{ "matcher": "bash|write_file", "command": "./check.sh", "timeout": 10 }],
//     "PostToolUse":      [{ "matcher": "*", "command": "..." }],
//     "UserPromptSubmit": [{ "command": "..." }],
//     "Stop":             [{ "command": "..." }]
//   }
// }
//
// Each hook gets a JSON document on stdin and env vars AGENT_STUDIO_EVENT / _TOOL / _AGENT / _WORKSPACE.
// Exit 0 = continue (stdout may be JSON with decision/reason/updatedInput/updatedOutput/additionalContext,
// or plain text that is injected as context / appended to tool output). Exit 2 = block (stderr is the reason).
// Any other exit code or a timeout is a non-blocking error that is only logged.

struct ShellHookSpec: Codable, Equatable {
    var matcher: String?
    var command: String
    var timeout: Double?
    var enabled: Bool?

    var isEnabled: Bool { enabled ?? true }
    var timeoutSeconds: Double { max(1, min(timeout ?? 30, 600)) }

    func matches(tool: String?) -> Bool {
        guard let tool else { return true }
        let m = (matcher ?? "").trimmingCharacters(in: .whitespaces)
        if m.isEmpty || m == "*" { return true }
        return tool.range(of: "^(?:\(m))$", options: .regularExpression) != nil
    }
}

struct ShellHookConfig: Codable, Equatable {
    var hooks: [String: [ShellHookSpec]] = [:]

    var totalCount: Int { hooks.values.reduce(0) { $0 + $1.count } }

    static let example = """
    {
      "hooks": {
        "PreToolUse": [
          { "matcher": "bash", "command": "grep -q 'git push' && { echo '不允许 git push' >&2; exit 2; } || exit 0", "timeout": 10 }
        ],
        "PostToolUse": [],
        "UserPromptSubmit": [],
        "Stop": []
      }
    }
    """

    /// Returns the config plus human-readable problems. A config with problems is rejected as a whole.
    static func parse(_ text: String) -> (ShellHookConfig?, [String]) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return (ShellHookConfig(), []) }
        guard let data = trimmed.data(using: .utf8), let cfg = try? JSONDecoder().decode(ShellHookConfig.self, from: data) else {
            return (nil, ["JSON 格式不正确（需要 {\"hooks\": {事件: [ {command: …} ]}}）"])
        }
        var problems: [String] = []
        let valid = Set(HookEvent.allCases.map(\.rawValue))
        for (event, specs) in cfg.hooks {
            if !valid.contains(event) { problems.append("未知事件 \(event)（可用：\(HookEvent.allCases.map(\.rawValue).joined(separator: "、"))）"); continue }
            for (i, s) in specs.enumerated() {
                if s.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { problems.append("\(event)[\(i)] 缺少 command") }
                if let m = s.matcher, !m.isEmpty, m != "*", (try? NSRegularExpression(pattern: m)) == nil { problems.append("\(event)[\(i)] matcher 不是有效的正则：\(m)") }
            }
        }
        return problems.isEmpty ? (cfg, []) : (nil, problems)
    }
}

struct HookProcessResult: Equatable {
    var exitCode: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool
}

enum HookProcess {
    static func run(command: String, stdin: String, cwd: URL, env: [String: String], timeout: TimeInterval) async -> HookProcessResult {
        await withCheckedContinuation { (cont: CheckedContinuation<HookProcessResult, Never>) in
            DispatchQueue.global().async { cont.resume(returning: runSync(command: command, stdin: stdin, cwd: cwd, env: env, timeout: timeout)) }
        }
    }

    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ d: Data) { lock.withLock { data = d } }
        var text: String { lock.withLock { String(decoding: data.prefix(200_000), as: UTF8.self) } }
    }

    static func runSync(command: String, stdin: String, cwd: URL, env: [String: String], timeout: TimeInterval) -> HookProcessResult {
        signal(SIGPIPE, SIG_IGN)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = cwd
        var environment = ShellRunner.environment
        for (k, v) in env { environment[k] = v }
        process.environment = environment
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch {
            return HookProcessResult(exitCode: -1, stdout: "", stderr: "无法启动：\(error.localizedDescription)", timedOut: false)
        }
        let group = DispatchGroup()
        let out = Sink(), err = Sink()
        group.enter()
        DispatchQueue.global().async { out.set(outPipe.fileHandleForReading.readDataToEndOfFile()); group.leave() }
        group.enter()
        DispatchQueue.global().async { err.set(errPipe.fileHandleForReading.readDataToEndOfFile()); group.leave() }
        let payload = Data(stdin.utf8)
        DispatchQueue.global().async {
            try? inPipe.fileHandleForWriting.write(contentsOf: payload)
            try? inPipe.fileHandleForWriting.close()
        }
        var timedOut = false
        if done.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            _ = done.wait(timeout: .now() + 2)
        }
        _ = group.wait(timeout: .now() + 2)
        return HookProcessResult(exitCode: process.isRunning ? -1 : process.terminationStatus, stdout: out.text, stderr: err.text, timedOut: timedOut)
    }
}

struct HookDecision: Equatable {
    var block: String?
    var updatedInput: JSONValue?
    var updatedOutput: String?
    var context: String?
    var note: String?   // non-blocking problem, for the activity log
}

struct PromptBlocked: LocalizedError {
    var reason: String
    var errorDescription: String? { "提示被钩子拦截：\(reason)" }
}

@MainActor
final class ShellHookManager {
    let configURL: URL?
    let workspace: URL
    var enabled = true
    private(set) var config = ShellHookConfig()
    private(set) var errors: [String] = []
    var log: ((String) -> Void)?
    var onChange: (() -> Void)?
    /// Consecutive forced continuations per agent (guards against a Stop hook that never lets go).
    private var stopStreak: [String: Int] = [:]
    static let maxStopStreak = 3

    init(configURL: URL?, workspace: URL) {
        self.configURL = configURL
        self.workspace = workspace
        load()
    }

    var rawText: String {
        guard let configURL, let t = try? String(contentsOf: configURL, encoding: .utf8) else { return "" }
        return t
    }

    func load() {
        errors = []
        config = ShellHookConfig()
        guard let configURL, FileManager.default.fileExists(atPath: configURL.path) else { onChange?(); return }
        let (cfg, problems) = ShellHookConfig.parse(rawText)
        if let cfg { config = cfg } else { errors = problems }
        onChange?()
    }

    /// Validates, then writes the file. Returns problems (empty on success).
    @discardableResult
    func save(text: String) -> [String] {
        let (cfg, problems) = ShellHookConfig.parse(text)
        guard cfg != nil, let configURL else { return problems.isEmpty ? ["没有配置文件路径"] : problems }
        try? FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try text.write(to: configURL, atomically: true, encoding: .utf8) } catch { return ["写入失败：\(error.localizedDescription)"] }
        load()
        return []
    }

    func specs(_ event: HookEvent, tool: String? = nil) -> [ShellHookSpec] {
        guard enabled else { return [] }
        return (config.hooks[event.rawValue] ?? []).filter { $0.isEnabled && $0.matches(tool: tool) }
    }

    // MARK: Interpretation (pure; unit-tested)

    static func interpret(_ r: HookProcessResult, event: HookEvent) -> HookDecision {
        var d = HookDecision()
        if r.timedOut { d.note = "超时"; return d }
        let out = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let err = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.exitCode == 2 {
            d.block = !err.isEmpty ? err : (!out.isEmpty ? String(out.prefix(500)) : "钩子返回退出码 2")
            return d
        }
        if r.exitCode != 0 {
            d.note = "退出码 \(r.exitCode)\(err.isEmpty ? "" : "：\(err.prefix(200))")"
            return d
        }
        guard !out.isEmpty else { return d }
        if out.hasPrefix("{"), let v = JSONValue.parse(out), v.objectValue != nil {
            if v["decision"]?.stringValue == "block" { d.block = v["reason"]?.stringValue ?? "钩子要求阻止" }
            if let u = v["updatedInput"], u.objectValue != nil { d.updatedInput = u }
            if let s = v["updatedOutput"]?.stringValue { d.updatedOutput = s }
            if let c = v["additionalContext"]?.stringValue, !c.isEmpty { d.context = c }
            return d
        }
        d.context = String(out.prefix(20_000))
        return d
    }

    // MARK: Execution

    private func payload(_ event: HookEvent, agent: String, cwd: URL, extra: [String: JSONValue]) -> String {
        var o: [String: JSONValue] = ["hook_event_name": .string(event.rawValue), "agent": .string(agent), "cwd": .string(cwd.path)]
        for (k, v) in extra { o[k] = v }
        return JSONValue.object(o).jsonString()
    }

    private func execute(_ spec: ShellHookSpec, event: HookEvent, tool: String?, agent: String, cwd: URL, extra: [String: JSONValue]) async -> HookDecision {
        let input = payload(event, agent: agent, cwd: cwd, extra: extra)
        let env = ["AGENT_STUDIO_EVENT": event.rawValue, "AGENT_STUDIO_TOOL": tool ?? "", "AGENT_STUDIO_AGENT": agent, "AGENT_STUDIO_WORKSPACE": workspace.path]
        let r = await HookProcess.run(command: spec.command, stdin: input, cwd: cwd, env: env, timeout: spec.timeoutSeconds)
        let d = Self.interpret(r, event: event)
        let label = "\(event.rawValue)\(tool.map { ":\($0)" } ?? "")"
        if let b = d.block { log?("\(label) 拦截：\(b.prefix(120))") }
        else if let n = d.note { log?("\(label) 钩子出错（已忽略）：\(n)") }
        return d
    }

    func runPrompt(_ text: String, agent: String) async -> PromptOutcome? {
        var contexts: [String] = []
        for s in specs(.userPromptSubmit) {
            let d = await execute(s, event: .userPromptSubmit, tool: nil, agent: agent, cwd: workspace, extra: ["prompt": .string(text)])
            if let b = d.block { return .block(b) }
            if let c = d.context { contexts.append(c) }
        }
        return contexts.isEmpty ? nil : .inject(contexts.joined(separator: "\n"))
    }

    func runPre(_ call: ToolCallInfo) async -> PreToolOutcome {
        var current = call.input
        for s in specs(.preToolUse, tool: call.name) {
            let d = await execute(s, event: .preToolUse, tool: call.name, agent: call.agentName, cwd: call.cwd,
                                  extra: ["tool_name": .string(call.name), "tool_input": current, "tool_use_id": .string(call.id)])
            if let b = d.block { return .block(b) }
            if let u = d.updatedInput { current = u }
        }
        return current == call.input ? .proceed : .modify(current)
    }

    func runPost(_ call: ToolCallInfo, output: String) async -> String {
        var current = output
        for s in specs(.postToolUse, tool: call.name) {
            let d = await execute(s, event: .postToolUse, tool: call.name, agent: call.agentName, cwd: call.cwd,
                                  extra: ["tool_name": .string(call.name), "tool_input": call.input, "tool_output": .string(String(current.prefix(200_000))), "tool_use_id": .string(call.id)])
            if let u = d.updatedOutput { current = u }
            if let b = d.block { current += "\n[钩子反馈] \(b)" }
            if let c = d.context { current += "\n[钩子] \(c)" }
        }
        return current
    }

    func runStop(_ messages: [ChatMessage], agent: String) async -> String? {
        let streak = stopStreak[agent] ?? 0
        if streak >= Self.maxStopStreak { stopStreak[agent] = 0; log?("Stop 钩子连续要求继续 \(streak) 次，已放行"); return nil }
        let lastText = messages.last(where: { $0.role == .assistant })?.text ?? ""
        for s in specs(.stop) {
            let d = await execute(s, event: .stop, tool: nil, agent: agent, cwd: workspace,
                                  extra: ["stop_hook_active": .bool(streak > 0), "last_assistant_message": .string(String(lastText.prefix(20_000)))])
            if let b = d.block { stopStreak[agent] = streak + 1; return b }
        }
        stopStreak[agent] = 0
        return nil
    }
}
