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
        var finalText = ""
        while true {
            try Task.checkCancellation()
            turns += 1
            if turns > config.maxTurns {
                emit(.notice("已达到最大轮数 \(config.maxTurns)，停止"))
                finalText = "Stopped after \(config.maxTurns) turns."
                break
            }

            emit(.roundStarted(turns, limit: config.maxTurns))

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

            let system = harness.systemPrompt(for: self, relevantMemories: relevantMemories)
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
                if force == nil { force = await goal.stopCheck(messages: messages, runner: self) }
                if let force {
                    append(ChatMessage.user(force, synthetic: true))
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
}
