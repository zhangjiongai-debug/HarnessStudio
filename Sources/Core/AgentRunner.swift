import Foundation

enum AgentEvent {
    case messageAppended(ChatMessage)
    case messagesReplaced([ChatMessage])
    case streamDelta(StreamDelta)
    case roundStarted(Int, limit: Int)
    case streamReset
    case toolStarted(id: String, name: String, input: JSONValue)
    case toolFinished(id: String, name: String, output: String, isError: Bool)
    case notice(String)
    case usage(TokenUsage)
    case todosChanged([TodoItem])
}

struct RunnerConfig {
    var name: String = "lead"
    var role: RunnerRole = .main
    var maxTurns: Int = 80
    var maxTokensContinuationCap: Int = 3
    var excludedTools: Set<String> = []
    var onlyTools: Set<String>? = nil
    var extraSystem: String = ""
    var useMemory: Bool = true
    var autoExtractMemory: Bool = true
    var stream: Bool = true
    var rootSessionID: UUID? = nil
    var rootAgentName: String? = nil
}

enum RunnerRole { case main, subagent, teammate }

/// Detects repetitive or stalled read-only exploration so the agent transitions from endless
/// re-reading to explicit conclusions and concrete implementation.
struct InvestigationStallTracker {
    var consecutiveReadOnlyRounds = 0
    var exactSignatures: [String: Int] = [:]
    var fileReadCounts: [String: Int] = [:]
    var lastCompletedTodos = 0

    static let readOnlyTools: Set<String> = [
        "read_file", "read_image", "glob", "load_skill",
        "memory_search", "list_tasks", "get_task", "goal_status", "check_background"
    ]
    static let neutralMetaTools: Set<String> = ["todo_write", "compact", "list_crons", "list_teammates"]

    static func isReadOnlyShell(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        // Output redirection (excluding 2>/dev/null or >&2) or in-place flags mutate files.
        let stripped = trimmed
            .replacingOccurrences(of: #"2>\s*/dev/null"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\d*>&\d+"#, with: "", options: .regularExpression)
        if stripped.contains(">") || stripped.range(of: #"\bsed\s+-i\b|\bperl\s+-[a-zA-Z]*i"#, options: .regularExpression) != nil {
            return false
        }
        let segments = stripped.components(separatedBy: CharacterSet(charactersIn: ";&|\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !segments.isEmpty else { return true }
        let readVerbs: Set<String> = [
            "cd", "pwd", "ls", "cat", "head", "tail", "sed", "awk", "grep", "egrep", "fgrep", "rg",
            "find", "wc", "echo", "printf", "which", "whereis", "stat", "file", "du", "df", "true"
        ]
        for seg in segments {
            let tokens = seg.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard let first = tokens.first else { continue }
            if first == "git" {
                let sub = tokens.dropFirst().first { !$0.hasPrefix("-") } ?? ""
                if !["status", "log", "diff", "show", "branch", "rev-parse", "ls-files", "grep"].contains(sub) {
                    return false
                }
                continue
            }
            if !readVerbs.contains(first) { return false }
        }
        return true
    }

    mutating func reset() {
        consecutiveReadOnlyRounds = 0
        exactSignatures.removeAll()
        fileReadCounts.removeAll()
    }

    mutating func recordRound(calls: [(id: String, name: String, input: JSONValue)], completedTodos: Int) -> String? {
        guard !calls.isEmpty else { return nil }
        let todoAdvanced = completedTodos > lastCompletedTodos
        lastCompletedTodos = completedTodos

        var sawAction = false
        var sawInvestigation = false
        var duplicateLabels: [String] = []

        for (_, name, input) in calls {
            if Self.neutralMetaTools.contains(name) { continue }
            if name == "bash" {
                let cmd = input["command"]?.stringValue ?? ""
                if Self.isReadOnlyShell(cmd) {
                    sawInvestigation = true
                    let norm = cmd.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
                    let sig = "bash:\(norm)"
                    let count = (exactSignatures[sig] ?? 0) + 1
                    exactSignatures[sig] = count
                    if count >= 2 { duplicateLabels.append("bash(\(String(norm.prefix(60)))) ×\(count)") }
                } else {
                    sawAction = true
                }
                continue
            }
            if Self.readOnlyTools.contains(name) {
                sawInvestigation = true
                let sig: String
                switch name {
                case "read_file", "read_image":
                    let path = input["path"]?.stringValue ?? "?"
                    let off = input["offset"]?.intValue ?? 1
                    let lim = input["limit"]?.intValue ?? 0
                    sig = "\(name):\(path):\(off):\(lim)"
                    let fCount = (fileReadCounts[path] ?? 0) + 1
                    fileReadCounts[path] = fCount
                    let sCount = (exactSignatures[sig] ?? 0) + 1
                    exactSignatures[sig] = sCount
                    let short = URL(fileURLWithPath: path).lastPathComponent
                    if sCount >= 2 {
                        duplicateLabels.append("\(name)(\(short), offset=\(off)) ×\(sCount)")
                    } else if fCount == 4 || (fCount >= 7 && fCount % 3 == 1) {
                        duplicateLabels.append("\(short) read \(fCount) times")
                    }
                    continue
                case "glob":
                    let pat = input["pattern"]?.stringValue ?? "?"
                    sig = "glob:\(pat)"
                case "load_skill":
                    let sk = input["name"]?.stringValue ?? "?"
                    sig = "load_skill:\(sk)"
                default:
                    sig = "\(name):\(input.jsonString())"
                }
                let count = (exactSignatures[sig] ?? 0) + 1
                exactSignatures[sig] = count
                if count >= 2 {
                    duplicateLabels.append("\(ContextCompactor.describeToolCall(name, input)) ×\(count)")
                }
            } else {
                sawAction = true
            }
        }

        if sawAction {
            reset()
            return nil
        }
        guard sawInvestigation else { return nil }
        if todoAdvanced {
            consecutiveReadOnlyRounds = max(0, consecutiveReadOnlyRounds - 2)
        } else {
            consecutiveReadOnlyRounds += 1
        }

        let prolongedStall = consecutiveReadOnlyRounds >= 8 && (consecutiveReadOnlyRounds - 8) % 6 == 0
        guard !duplicateLabels.isEmpty || prolongedStall else { return nil }

        var reasons: [String] = []
        if !duplicateLabels.isEmpty { reasons.append("repeated lookups: \(duplicateLabels.joined(separator: ", "))") }
        if consecutiveReadOnlyRounds >= 8 { reasons.append("\(consecutiveReadOnlyRounds) consecutive read-only rounds without edits") }
        return """
        <stall-guard>
        Repetitive or prolonged investigation detected (\(reasons.joined(separator: "; "))).
        Do NOT re-read files or re-run searches you already inspected.
        In your very next reply, write in plain text:
        1. Confirmed facts (exact files, symbols, and behaviors already verified).
        2. The single concrete missing fact blocking implementation (if any).
        If no concrete blocker remains, proceed immediately to edit_file / write_file (or give your final answer if no code edit is needed).
        </stall-guard>
        """
    }
}

/// s01 + s15: the agent loop. One `while` around a model call and tool dispatch,
/// with every other mechanism plugged in at fixed points.
@MainActor
final class AgentRunner {
    let id: UUID
    var config: RunnerConfig
    unowned let harness: Harness
    var messages: [ChatMessage]
    let todo = TodoManager()
    let goal: GoalController
    var cwdOverride: URL?
    var observer: ((AgentEvent) -> Void)?
    private(set) var usage = TokenUsage()
    private(set) var isRunning = false
    var compactRequested = false
    private var roundsSinceTodo = 0

    init(id: UUID = UUID(), harness: Harness, config: RunnerConfig, messages: [ChatMessage] = []) {
        self.id = id
        self.harness = harness
        self.config = config
        self.messages = messages
        self.goal = GoalController()
        todo.onChange = { [weak self] items in self?.observer?(.todosChanged(items)) }
        goal.blockCap = harness.settings.goalBlockCap
        harness.track(self)
    }

    var name: String { config.name }
    var cwd: URL { cwdOverride ?? harness.cwd(for: config.name) }
    var effectiveRootSessionID: UUID? { config.rootSessionID ?? (config.role == .main ? id : nil) }
    var effectiveRootAgentName: String { config.rootAgentName ?? config.name }
    var context: ToolContext {
        ToolContext(cwd: cwd, agentName: config.name, depth: config.role == .subagent ? 1 : 0,
                    sessionID: id, rootSessionID: effectiveRootSessionID, rootAgentName: effectiveRootAgentName)
    }

    func emit(_ e: AgentEvent) { observer?(e) }

    private func append(_ m: ChatMessage) {
        messages.append(m)
        emit(.messageAppended(m))
    }

    /// Ensures every tool_use has a matching tool_result (after cancellation or a crash).
    func repairDanglingToolUses() {
        var i = 0
        var changed = false
        while i < messages.count {
            let m = messages[i]
            if m.role == .assistant && m.hasToolUse {
                let ids = m.toolUses.map { $0.id }
                let next = i + 1 < messages.count ? messages[i + 1] : nil
                let answered = Set(next?.blocks.compactMap { b -> String? in if case .toolResult(let id, _, _) = b { return id }; return nil } ?? [])
                let missing = ids.filter { !answered.contains($0) }
                if !missing.isEmpty {
                    let blocks = missing.map { ContentBlock.toolResult(toolUseId: $0, content: "Error: interrupted before completion", isError: true) }
                    if let next, next.isToolResultMessage {
                        messages[i + 1].blocks = blocks + messages[i + 1].blocks
                    } else {
                        messages.insert(ChatMessage(role: .user, blocks: blocks, synthetic: true), at: i + 1)
                    }
                    changed = true
                }
            }
            i += 1
        }
        if changed { emit(.messagesReplaced(messages)) }
    }

    var activeRequest: String {
        messages.last { $0.isTaskAnchor }?.taskRequest ?? ""
    }

    /// Runs one user turn (or a continuation when `userText` is nil) until the model stops.
    @discardableResult
    func run(_ userText: String?, images: [ImageRef] = []) async throws -> String {
        isRunning = true
        defer { isRunning = false }
        repairDanglingToolUses()
        goal.beginQuery()

        if let userText {
            var blocks: [ContentBlock] = [.text(userText)] + images.map { ContentBlock.image($0) }
            if config.role == .main {
                for extra in try await harness.hooks.runPrompt(userText) { blocks.append(.text(extra)) }
            }
            append(ChatMessage(role: .user, blocks: blocks))
        }

        var relevantMemories = ""
        if config.role == .main && config.useMemory && harness.settings.memoryEnabled {
            relevantMemories = await harness.memory.loadRelevant(messages)
            if !relevantMemories.isEmpty { emit(.notice("已调取相关记忆")) }
        }

        var reactiveRetries = 0
        var maxTokensContinuations = 0
        var turns = 0
        var advanceTurn = true
        var sentInitialTodoReminder = false
        var stallTracker = InvestigationStallTracker()
        stallTracker.lastCompletedTodos = todo.items.filter { $0.status == "completed" }.count
        var finalText = ""

        if userText == nil, harness.pendingInjections(for: self).isEmpty,
           let last = messages.last, last.role == .assistant, !last.hasToolUse {
            append(ChatMessage.user("[Continue] Resume from your summary above and proceed directly with the next concrete step.", synthetic: true))
        }

        while true {
            try Task.checkCancellation()
            if advanceTurn {
                turns += 1
                if turns > config.maxTurns {
                    if let handoff = await generateTurnLimitHandoff() {
                        append(ChatMessage.assistant(handoff))
                        finalText = handoff
                    } else {
                        finalText = "Stopped after \(config.maxTurns) turns."
                    }
                    emit(.notice("已达到最大轮数 \(config.maxTurns)，停止"))
                    break
                }
                emit(.roundStarted(turns, limit: config.maxTurns))
            }
            advanceTurn = true

            // s11/s13: deliver background results and team events before the model call.
            let injections = harness.pendingInjections(for: self)
            if !injections.isEmpty { append(ChatMessage.user(injections.joined(separator: "\n\n"), synthetic: true)) }

            // s08: compaction pipeline.
            let before = messages.count
            let prepared = await harness.compactor.prepare(messages, activeRequest: activeRequest)
            if prepared.count != before || prepared != messages {
                messages = prepared
                emit(.messagesReplaced(messages))
            }

            let system = harness.systemPrompt(for: self, relevantMemories: relevantMemories, turnInfo: (current: turns, limit: config.maxTurns))
            let tools = harness.toolSpecs(for: self)
            guard let provider = harness.provider else { throw ProviderError.notConfigured("请先在设置中添加并选择模型") }
            let request = ModelRequest(system: system, messages: messages, tools: tools,
                                       maxTokens: nil, temperature: nil)
            emit(.streamReset)
            let response: ModelResponse
            var deltaHandler: DeltaHandler? = nil
            if config.stream {
                deltaHandler = { [weak self] (d: StreamDelta) in self?.emit(.streamDelta(d)) }
            }
            do {
                response = try await provider.complete(request, onDelta: deltaHandler)
            } catch let e as ProviderError where e.isPromptTooLong && reactiveRetries < 1 {
                reactiveRetries += 1
                emit(.notice("提示过长，执行被动压缩后重试"))
                messages = await harness.compactor.compactHistory(messages, activeRequest: activeRequest, label: "Reactive compact")
                emit(.messagesReplaced(messages))
                advanceTurn = false
                continue
            }
            usage = usage + response.usage
            emit(.usage(usage))
            var blocks = response.blocks
            if blocks.isEmpty { blocks = [.text("")] }
            append(ChatMessage(role: .assistant, blocks: blocks))

            let calls = response.blocks.compactMap { b -> (String, String, JSONValue)? in
                if case .toolUse(let i, let n, let inp) = b { return (i, n, inp) }; return nil
            }
            if response.stopReason == .maxTokens {
                if !calls.isEmpty {
                    // Never execute tool calls whose JSON arguments were truncated at max_tokens.
                    let errMsg = "Error: response hit max_tokens before tool call arguments finished; tool was not executed. Retry with concise reasoning and smaller inputs/chunks."
                    var truncatedResults: [ContentBlock] = []
                    for (id, name, input) in calls {
                        emit(.toolStarted(id: id, name: name, input: input))
                        emit(.toolFinished(id: id, name: name, output: errMsg, isError: true))
                        truncatedResults.append(.toolResult(toolUseId: id, content: errMsg, isError: true))
                    }
                    if maxTokensContinuations < config.maxTokensContinuationCap {
                        maxTokensContinuations += 1
                        emit(.notice("单次输出达到上限，自动续跑（\(maxTokensContinuations)/\(config.maxTokensContinuationCap)）"))
                        truncatedResults.append(.text("[Max tokens reached] Your tool call was cut off by the output token limit and was not executed. Keep reasoning brief and retry with smaller tool arguments (for example, split large file writes into smaller pieces)."))
                        append(ChatMessage(role: .user, blocks: truncatedResults))
                        advanceTurn = false
                        continue
                    } else {
                        append(ChatMessage(role: .user, blocks: truncatedResults))
                        emit(.notice("单次输出连续 \(config.maxTokensContinuationCap) 次达到 token 上限，已暂停；可在「设置 → 模型」中调高单次输出上限或改为自动后继续"))
                        finalText = response.text
                        break
                    }
                } else {
                    if maxTokensContinuations < config.maxTokensContinuationCap {
                        maxTokensContinuations += 1
                        emit(.notice("单次输出达到上限，自动续跑（\(maxTokensContinuations)/\(config.maxTokensContinuationCap)）"))
                        let prompt: String
                        if response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            prompt = "[Max tokens reached] Your previous response exhausted the output token limit during reasoning before emitting any text or tool call. Keep reasoning brief and immediately proceed with the next concrete tool call or concise reply, splitting large steps into smaller chunks if needed."
                        } else {
                            prompt = "[Max tokens reached] Your previous response was cut off by the output token limit. Continue directly from where you stopped without repeating already-written content, or split remaining work into smaller tool calls."
                        }
                        append(ChatMessage.user(prompt, synthetic: true))
                        advanceTurn = false
                        continue
                    } else {
                        emit(.notice("单次输出连续 \(config.maxTokensContinuationCap) 次达到 token 上限，已暂停；可在「设置 → 模型」中调高单次输出上限或改为自动后继续"))
                        finalText = response.text
                        break
                    }
                }
            }
            maxTokensContinuations = 0
            if calls.isEmpty {
                finalText = response.text
                // s04/s17: Stop hooks may force the loop to continue (e.g. goal evaluator).
                var force = await harness.hooks.runStop(messages, agent: config.name)
                var isGoalContinuation = false
                if force == nil {
                    force = await goal.stopCheck(messages: messages, runner: self)
                    isGoalContinuation = (force != nil)
                }
                if let force {
                    append(ChatMessage.user(force, synthetic: true))
                    if isGoalContinuation {
                        turns = 0
                        reactiveRetries = 0
                    }
                    continue
                }
                break
            }

            var results: [ContentBlock] = []
            var toolImages: [ImageRef] = []
            var usedTodo = false
            for (id, name, input) in calls {
                if Task.isCancelled {
                    results.append(.toolResult(toolUseId: id, content: "Error: cancelled by user", isError: true))
                    continue
                }
                let info = ToolCallInfo(id: id, name: name, input: input, agentName: config.name, cwd: cwd, sessionID: effectiveRootSessionID)
                emit(.toolStarted(id: id, name: name, input: input))
                let pre = await harness.hooks.runPre(info)
                var output: String
                var isError: Bool
                var effective = info
                if case .modify(let newInput) = pre { effective.input = newInput }
                if case .block(let reason) = pre {
                    output = "Permission denied: \(reason)"
                    isError = true
                } else {
                    let toolOut = await harness.registry.dispatchOutput(name, input: effective.input, context: context)
                    output = await harness.hooks.runPost(effective, output: toolOut.text)
                    isError = toolOut.isError || output.hasPrefix("Error:")
                    if !isError {
                        for img in toolOut.images where !toolImages.contains(img) {
                            toolImages.append(img)
                        }
                    }
                }
                if name == "todo_write" { usedTodo = true }
                emit(.toolFinished(id: id, name: name, output: output, isError: isError))
                results.append(.toolResult(toolUseId: id, content: output, isError: isError))
            }
            results += toolImages.map { ContentBlock.image($0) }
            roundsSinceTodo = usedTodo ? 0 : roundsSinceTodo + 1
            if todo.hasOpenItems && roundsSinceTodo >= 3 {
                results.append(.text("<reminder>Update your todos.</reminder>"))
                roundsSinceTodo = 0
            } else if config.role == .main && todo.items.isEmpty && turns >= 4 && !sentInitialTodoReminder {
                results.append(.text("<reminder>Multi-step work in progress without a plan. Call todo_write to record concrete steps (investigation, implementation, verification) and mark the active step in_progress.</reminder>"))
                sentInitialTodoReminder = true
            }
            let completedTodos = todo.items.filter { $0.status == "completed" }.count
            if let stallWarning = stallTracker.recordRound(calls: calls, completedTodos: completedTodos) {
                results.append(.text(stallWarning))
            }
            append(ChatMessage(role: .user, blocks: results))

            if compactRequested {
                compactRequested = false
                messages = await harness.compactor.compactHistory(messages, activeRequest: activeRequest, label: "Compacted on request")
                emit(.messagesReplaced(messages))
            }
        }

        if config.role == .main && config.autoExtractMemory && harness.settings.memoryEnabled && harness.settings.autoExtractMemory {
            let snapshot = messages
            let memory = harness.memory
            Task { @MainActor in
                await memory.extract(from: snapshot)
                await memory.consolidate()
            }
        }
        return finalText
    }

    /// Requests one final tool-free handoff summary when the turn budget is exhausted mid-work,
    /// so the user sees confirmed findings and can resume cleanly instead of a blank cutoff.
    private func generateTurnLimitHandoff() async -> String? {
        guard config.role == .main,
              let provider = harness.provider,
              messages.last?.role != .assistant else { return nil }
        let base = await harness.compactor.prepare(messages, activeRequest: activeRequest)
        let prompt = ChatMessage.user(
            "[Turn limit reached] You have reached the \(config.maxTurns)-turn limit for this run. Without calling any tools, write a concise handoff summary in the user's language: (1) confirmed findings and any files modified so far, and (2) the exact next concrete step to resume from.",
            synthetic: true
        )
        let req = ModelRequest(
            system: harness.systemPrompt(for: self),
            messages: base + [prompt],
            tools: [],
            maxTokens: 1024,
            temperature: nil
        )
        emit(.streamReset)
        var deltaHandler: DeltaHandler? = nil
        if config.stream {
            deltaHandler = { [weak self] (d: StreamDelta) in self?.emit(.streamDelta(d)) }
        }
        guard let resp = try? await provider.complete(req, onDelta: deltaHandler) else { return nil }
        let clean = resp.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != "(mock: no more responses)" else { return nil }
        usage = usage + resp.usage
        emit(.usage(usage))
        return clean
    }
}
