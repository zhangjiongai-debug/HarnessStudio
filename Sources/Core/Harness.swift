import Foundation

struct HarnessSettings: Codable, Equatable {
    var permissionMode: PermissionMode = .ask
    /// Antigravity-style macOS Seatbelt (`sandbox-exec`) terminal isolation for `bash`.
    var sandboxEnabled = true
    var sandboxAllowNetwork = false
    var sandboxAllowedWritePaths: [String] = []
    /// Command prefix rules evaluated with strict precedence: Deny > Ask > Allow.
    var allowedCommandPrefixes: [String] = []
    var deniedCommandPrefixes: [String] = []
    /// Automatic pre-edit / pre-bash file snapshots for 1-click rewind & diff review.
    var checkpointsEnabled = true
    var memoryEnabled = true
    var autoExtractMemory = true
    /// False by default: automatically scales compaction threshold to min(80% of model window, contextSoftCapTokens).
    var customContextLimit = false
    var contextCharLimit = 100_000
    /// Soft token cap for auto compaction (0 disables the soft cap). Prevents 400k+ models from delaying cleanup indefinitely.
    var contextSoftCapTokens = 80_000
    /// Optional advanced tool groups (hidden by default in normal single-agent coding sessions to save prompt tokens & keep cache stable).
    var enableTeamTools = false
    var enableTaskGraphTools = false
    var enableScheduleTools = false
    var enableWorkflowTools = false
    /// False by default: interactive main sessions run without a fixed turn ceiling and rely on loop/stall guards.
    var limitTurns = false
    var maxTurns = 120
    /// Independent hard turn ceiling for unattended background/isolated cron runs.
    var backgroundMaxTurns = 80
    var doomLoopProtection = true
    var goalBlockCap = 8
    var autoWake = true
    var shellHooksEnabled = true
    /// Built-in AI browser tools (browser_*), backed by an isolated headless Chrome.
    var browserEnabled = true
    /// Size of the floating window the browser moves into while the user has to step in (centred on the main window).
    var browserFloatWidth = 800.0
    var browserFloatHeight = 520.0
    /// Subagent defaults: turn ceiling and wall-clock limit (seconds).
    var subagentMaxTurns = 30
    var subagentTimeoutSeconds = 900
    /// External coding agents spoken to over the Agent Client Protocol (ACP).
    var acpAgents: [ACPAgentConfig] = []

    var effectiveInteractiveMaxTurns: Int {
        limitTurns ? max(1, maxTurns) : 0
    }

    init() {}

    // Tolerant decoding so configs saved by older versions keep loading.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = HarnessSettings()
        permissionMode = try c.decodeIfPresent(PermissionMode.self, forKey: .permissionMode) ?? d.permissionMode
        sandboxEnabled = try c.decodeIfPresent(Bool.self, forKey: .sandboxEnabled) ?? d.sandboxEnabled
        sandboxAllowNetwork = try c.decodeIfPresent(Bool.self, forKey: .sandboxAllowNetwork) ?? d.sandboxAllowNetwork
        sandboxAllowedWritePaths = try c.decodeIfPresent([String].self, forKey: .sandboxAllowedWritePaths) ?? d.sandboxAllowedWritePaths
        allowedCommandPrefixes = try c.decodeIfPresent([String].self, forKey: .allowedCommandPrefixes) ?? d.allowedCommandPrefixes
        deniedCommandPrefixes = try c.decodeIfPresent([String].self, forKey: .deniedCommandPrefixes) ?? d.deniedCommandPrefixes
        checkpointsEnabled = try c.decodeIfPresent(Bool.self, forKey: .checkpointsEnabled) ?? d.checkpointsEnabled
        memoryEnabled = try c.decodeIfPresent(Bool.self, forKey: .memoryEnabled) ?? d.memoryEnabled
        autoExtractMemory = try c.decodeIfPresent(Bool.self, forKey: .autoExtractMemory) ?? d.autoExtractMemory
        customContextLimit = try c.decodeIfPresent(Bool.self, forKey: .customContextLimit) ?? d.customContextLimit
        contextCharLimit = try c.decodeIfPresent(Int.self, forKey: .contextCharLimit) ?? d.contextCharLimit
        contextSoftCapTokens = try c.decodeIfPresent(Int.self, forKey: .contextSoftCapTokens) ?? d.contextSoftCapTokens
        enableTeamTools = try c.decodeIfPresent(Bool.self, forKey: .enableTeamTools) ?? d.enableTeamTools
        enableTaskGraphTools = try c.decodeIfPresent(Bool.self, forKey: .enableTaskGraphTools) ?? d.enableTaskGraphTools
        enableScheduleTools = try c.decodeIfPresent(Bool.self, forKey: .enableScheduleTools) ?? d.enableScheduleTools
        enableWorkflowTools = try c.decodeIfPresent(Bool.self, forKey: .enableWorkflowTools) ?? d.enableWorkflowTools
        limitTurns = try c.decodeIfPresent(Bool.self, forKey: .limitTurns) ?? d.limitTurns
        maxTurns = try c.decodeIfPresent(Int.self, forKey: .maxTurns) ?? d.maxTurns
        backgroundMaxTurns = try c.decodeIfPresent(Int.self, forKey: .backgroundMaxTurns) ?? d.backgroundMaxTurns
        doomLoopProtection = try c.decodeIfPresent(Bool.self, forKey: .doomLoopProtection) ?? d.doomLoopProtection
        goalBlockCap = try c.decodeIfPresent(Int.self, forKey: .goalBlockCap) ?? d.goalBlockCap
        autoWake = try c.decodeIfPresent(Bool.self, forKey: .autoWake) ?? d.autoWake
        shellHooksEnabled = try c.decodeIfPresent(Bool.self, forKey: .shellHooksEnabled) ?? d.shellHooksEnabled
        browserEnabled = try c.decodeIfPresent(Bool.self, forKey: .browserEnabled) ?? d.browserEnabled
        browserFloatWidth = try c.decodeIfPresent(Double.self, forKey: .browserFloatWidth) ?? d.browserFloatWidth
        browserFloatHeight = try c.decodeIfPresent(Double.self, forKey: .browserFloatHeight) ?? d.browserFloatHeight
        subagentMaxTurns = try c.decodeIfPresent(Int.self, forKey: .subagentMaxTurns) ?? d.subagentMaxTurns
        subagentTimeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .subagentTimeoutSeconds) ?? d.subagentTimeoutSeconds
        acpAgents = (try? c.decodeIfPresent([ACPAgentConfig].self, forKey: .acpAgents)) ?? d.acpAgents
    }
}

struct ActivityEntry: Identifiable, Equatable {
    let id = UUID()
    var date = Date()
    var source: String
    var text: String
}

enum WakeReason: Equatable {
    case cron(CronJob)
    case background(jobID: String, sessionID: UUID?)
    case team(from: String, sessionID: UUID?)
}

/// s15: one harness that owns every mechanism and plugs them into the same loop.
@MainActor
final class Harness {
    let workspace: URL
    let chatOnly: Bool
    var settings: HarnessSettings { didSet { applySettings() } }
    var provider: ModelProvider? {
        didSet {
            syncCompactorWithProvider()
        }
    }
    /// Optional separate model for the goal evaluator; falls back to `provider`.
    var evaluatorProvider: ModelProvider?
    /// Optional cheaper/faster auxiliary model for memory & compaction; falls back to `provider`.
    var lightweightProvider: ModelProvider?
    /// Fired when an auxiliary call (memory or compaction) finishes with non-zero usage.
    var onAuxiliaryUsage: ((UsageEntry) -> Void)?

    let registry = ToolRegistry()
    let hooks = HookBus()
    /// "始终允许" grants, scoped to the session (or, for calls without a session, to that agent) that approved them.
    /// In memory only: cleared when the app quits.
    var alwaysAllowedByScope: [String: Set<String>] = [:]
    /// Called after a scoped grant changes so the UI can refresh.
    var onAlwaysAllowedChange: (() -> Void)?

    /// Grant scope for a tool call: its root session, else the calling agent (teammates), else none.
    static func approvalScope(sessionID: UUID?, agentName: String) -> String? {
        if let sessionID { return "session:\(sessionID.uuidString)" }
        let agent = agentName.trimmingCharacters(in: .whitespaces)
        return agent.isEmpty ? nil : "agent:\(agent)"
    }
    static func sessionScope(_ id: UUID) -> String { "session:\(id.uuidString)" }

    func alwaysAllowed(scope: String?) -> Set<String> { scope.flatMap { alwaysAllowedByScope[$0] } ?? [] }
    func revokeAlwaysAllowed(scope: String, tool: String) {
        alwaysAllowedByScope[scope]?.remove(tool)
        if alwaysAllowedByScope[scope]?.isEmpty == true { alwaysAllowedByScope[scope] = nil }
        onAlwaysAllowedChange?()
    }
    let compactor: ContextCompactor
    let checkpoints: CheckpointStore
    let memory: MemoryStore
    let tasks: TaskStore
    let background = BackgroundManager()
    let cron: CronScheduler
    private(set) var team: TeamManager!
    let mcp = MCPManager()
    let workflows: WorkflowRuntime
    let skills: SkillLoader
    let shellHooks: ShellHookManager
    private(set) lazy var goalEvaluator: GoalEvaluator = PromptGoalEvaluator { [weak self] in self?.evaluatorProvider ?? self?.provider }

    var approvalHandler: ((ApprovalRequest) async -> ApprovalAnswer)?
    /// Fired when the user approves a reusable command prefix from an approval prompt so `AppModel` can persist it.
    var onAllowCommandPrefix: ((String) -> Void)?
    var onWake: ((WakeReason) -> Void)?
    var onActivity: ((ActivityEntry) -> Void)?
    var onStateChange: (() -> Void)?
    private(set) var activity: [ActivityEntry] = []
    var subagentCounter = 0
    private var cronTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// path -> agent -> modification date the agent last saw (per agent, so parallel agents don't mask each other's staleness).
    private var observedFileModDates: [String: [String: Date]] = [:]
    /// Live and recently finished subagents / ACP delegations, keyed by agent_id.
    var subagentHandles: [String: SubagentHandle] = [:]
    var subagentOrder: [String] = []
    /// Directories holding subagent profiles (agents/*.md); the workspace one is searched first.
    var agentDirectories: [URL] = []
    /// Usage made by subagents / teammates on behalf of a session (nil = no owning session).
    var onSessionUsage: ((UUID?, UsageEntry) -> Void)?
    private(set) lazy var acp: ACPManager = ACPManager(harness: self)
    struct WeakRunner { weak var value: AgentRunner? }
    private(set) var runners: [WeakRunner] = []

    var isBusy: Bool {
        !cronTasks.isEmpty || background.runningCount > 0 || team.all.contains { $0.status == "working" }
    }

    func track(_ r: AgentRunner) {
        runners.removeAll { $0.value == nil }
        runners.append(WeakRunner(value: r))
    }

    init(workspace: URL, settings: HarnessSettings = HarnessSettings(), extraSkillDirs: [URL] = [], extraAgentDirs: [URL] = [], hooksConfigURL: URL? = nil, chatOnly: Bool = false) {
        self.chatOnly = chatOnly
        self.workspace = workspace.standardizedFileURL
        self.settings = settings
        // The default path is a session routing key, not a source of chat resources.
        let workspace = chatOnly ? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) : self.workspace
        if !chatOnly { try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true) }
        compactor = ContextCompactor(transcriptDir: workspace.appendingPathComponent(".transcripts"),
                                     toolResultsDir: workspace.appendingPathComponent(".task_outputs/tool-results"))
        compactor.keepRecentResults = 8
        compactor.snipTrigger = 96
        compactor.snipTarget = 52
        checkpoints = CheckpointStore(workspace: workspace)
        memory = MemoryStore(directory: workspace.appendingPathComponent(".memory"))
        tasks = TaskStore(directory: workspace.appendingPathComponent(".tasks"))
        cron = CronScheduler(durableURL: workspace.appendingPathComponent(".scheduled_tasks.json"),
                             runsURL: workspace.appendingPathComponent(".runtime/cron_runs.json"))
        workflows = WorkflowRuntime(store: workspace.appendingPathComponent(".runtime"), workflowsDir: workspace.appendingPathComponent("workflows"), enabled: !chatOnly)
        skills = SkillLoader(directories: chatOnly ? [] : [workspace.appendingPathComponent("skills")] + extraSkillDirs)
        agentDirectories = chatOnly ? [] : [workspace.appendingPathComponent("agents")] + extraAgentDirs
        shellHooks = ShellHookManager(configURL: hooksConfigURL, workspace: workspace.standardizedFileURL)
        team = TeamManager(harness: self, mailboxDir: workspace.appendingPathComponent(".mailboxes"))
        mcp.registry = registry

        compactor.summarizer = { [weak self] system, prompt in
            guard let self, let p = self.lightweightProvider ?? self.provider else { throw ProviderError.notConfigured("no model") }
            let (text, usage) = try await p.askWithUsage(system: system, prompt: prompt, maxTokens: 2000)
            if usage.total > 0 {
                self.onAuxiliaryUsage?(UsageEntry(category: .compaction, providerName: p.providerDisplayName, model: p.modelIdentifier, usage: usage))
            }
            return text
        }
        compactor.onEvent = { [weak self] t in self?.log("压缩", t) }
        applySettings()
        guard !chatOnly else { return }
        memory.asker = { [weak self] prompt, maxTokens in
            guard let self, let p = self.lightweightProvider ?? self.provider else { throw ProviderError.notConfigured("no model") }
            let (text, usage) = try await p.askWithUsage(system: "", prompt: prompt, maxTokens: maxTokens)
            if usage.total > 0 {
                self.onAuxiliaryUsage?(UsageEntry(category: .memory, providerName: p.providerDisplayName, model: p.modelIdentifier, usage: usage))
            }
            return text
        }
        memory.onEvent = { [weak self] t in self?.log("记忆", t) }
        workflows.agent = { [weak self] prompt, maxTokens in
            guard let self, let p = self.provider else { throw ProviderError.notConfigured("no model") }
            let r = try await p.askDetailed(system: "Host OS: macOS. This workflow agent only responds to its supplied step; it has no direct shell or file tools. Reply in the language of the step instructions.", prompt: prompt, maxTokens: maxTokens)
            if r.usage.total > 0 {
                self.onAuxiliaryUsage?(UsageEntry(category: .workflow, providerName: p.providerDisplayName, model: p.modelIdentifier, usage: r.usage))
            }
            if r.stopReason == .maxTokens { throw WorkflowStepTruncated(maxTokens: maxTokens) }
            return r.text
        }
        let changed: () -> Void = { [weak self] in self?.onStateChange?() }
        checkpoints.onChange = changed
        checkpoints.onFilesRestored = { [weak self] urls in
            self?.refreshObservedFiles(urls)
        }
        memory.onChange = changed
        tasks.onChange = changed
        cron.onChange = changed
        workflows.onChange = changed
        mcp.onChange = changed
        team.onChange = changed
        background.onChange = changed
        background.onFinish = { [weak self] job in
            self?.log("后台", "\(job.id) \(job.status)：\(job.command.prefix(60))")
            if self?.settings.autoWake == true { self?.onWake?(.background(jobID: job.id, sessionID: job.sessionID)) }
        }
        cron.onDue = { [weak self] job in
            self?.dispatchCron(job)
        }
        team.bus.onDeliver = { [weak self] m in
            guard let self else { return }
            self.onStateChange?()
            if m.to == "lead", self.settings.autoWake { self.onWake?(.team(from: m.from, sessionID: self.team.leadSessionID)) }
        }
        shellHooks.log = { [weak self] t in self?.log("钩子", t) }
        shellHooks.onChange = changed
        registerBuiltinTools()
        installShellHooks()
        installHooks()
    }

    private func syncCompactorWithProvider() {
        let http = provider as? HTTPModelProvider
        compactor.includeThinkingInEstimate = (http?.profile.kind != .anthropic && http?.profile.kind.usesResponsesAPI != true)
        compactor.softCapTokens = settings.contextSoftCapTokens > 0 ? settings.contextSoftCapTokens : nil
        if settings.customContextLimit {
            compactor.modelContextTokens = nil
        } else if let model = http?.profile.model, !model.isEmpty {
            compactor.modelContextTokens = ProviderProfile.estimatedContextWindow(model: model)
        } else {
            compactor.modelContextTokens = nil
        }
    }

    private func applySettings() {
        compactor.contextCharLimit = settings.contextCharLimit
        syncCompactorWithProvider()
        shellHooks.enabled = !chatOnly && settings.shellHooksEnabled
    }

    // MARK: File modification tracking for safe edits

    private static func fileModDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    func recordFileObserved(_ url: URL, agent: String = "lead") {
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path
        if let mtime = Self.fileModDate(url) {
            observedFileModDates[key, default: [:]][agent] = mtime
        }
    }

    /// After a rewind/restore: every agent that had seen a restored file now sees the restored version.
    func refreshObservedFiles(_ urls: [URL]) {
        for url in urls {
            let key = url.standardizedFileURL.resolvingSymlinksInPath().path
            if let mtime = Self.fileModDate(url), let agents = observedFileModDates[key] {
                observedFileModDates[key] = agents.mapValues { _ in mtime }
            } else {
                observedFileModDates.removeValue(forKey: key)
            }
        }
    }

    func externalModificationError(for url: URL, displayPath: String, agent: String = "lead") -> String? {
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard let seen = observedFileModDates[key]?[agent], let disk = Self.fileModDate(url) else { return nil }
        if disk.timeIntervalSince(seen) > 0.001 {
            return "Error: '\(displayPath)' was modified on disk since it was last read. Call read_file to inspect the latest contents before editing."
        }
        return nil
    }

    func sandboxConfig(for cwd: URL, bypass: Bool) -> SandboxConfig? {
        guard settings.sandboxEnabled && !bypass else { return nil }
        var protected = [AppPaths.defaultSupportDir.path]
        if let hooksDir = shellHooks.configURL?.deletingLastPathComponent().path {
            protected.append(hooksDir)
        }
        return SandboxConfig(
            enabled: true,
            allowNetwork: settings.sandboxAllowNetwork,
            workspace: workspace,
            cwd: cwd,
            extraWritablePaths: settings.sandboxAllowedWritePaths,
            protectedWritePaths: protected
        )
    }

    func anchorMessageCount(for ctx: ToolContext) -> Int? {
        let targetID = ctx.rootSessionID ?? ctx.sessionID
        guard let targetID,
              let r = runners.first(where: { $0.value?.id == targetID })?.value else {
            return nil
        }
        return r.messages.lastIndex(where: { $0.isTaskAnchor })
    }

    /// User shell hooks run before the built-in ones, so the permission gate sees any input they rewrite
    /// and the large-output spill sees the output after they have transformed it.
    private func installShellHooks() {
        let sh = shellHooks
        hooks.onPromptGate("shell") { [weak sh] text in await sh?.runPrompt(text, agent: "lead") }
        hooks.onPreToolUse("shell") { [weak sh] call in await sh?.runPre(call) ?? .proceed }
        hooks.onPostToolUse("shell") { [weak sh] call, out in await sh?.runPost(call, output: out) ?? out }
        hooks.onStop("shell") { [weak sh] messages, agent in await sh?.runStop(messages, agent: agent) }
    }

    func log(_ source: String, _ text: String) {
        let e = ActivityEntry(source: source, text: text)
        activity.append(e)
        if activity.count > 1000 { activity.removeFirst(activity.count - 1000) }
        onActivity?(e)
    }

    func shutdown() {
        cron.stop()
        for (_, entry) in cronTasks { entry.task.cancel() }
        cronTasks.removeAll()
        for r in cron.runs where r.status == "running" {
            cron.finishRun(r.id, status: "cancelled", summary: "Cancelled on shutdown")
        }
        team.stopAll()
        for h in subagentHandles.values where h.isRunning { h.requestCancel() }
        acp.shutdown()
        mcp.disconnectAll()
        for j in background.all where j.status == "running" { background.cancel(j.id) }
    }

    func isCronRunning(_ id: String) -> Bool {
        cron.isRunning(id) || cronTasks[id] != nil
    }

    @discardableResult
    func stopCronRun(_ id: String) -> Bool {
        var stopped = false
        if let entry = cronTasks.removeValue(forKey: id) {
            entry.task.cancel()
            stopped = true
        }
        for r in cron.runs where r.jobID == id && r.status == "running" {
            cron.finishRun(r.id, status: "cancelled", summary: "已手动停止")
            stopped = true
        }
        if stopped {
            log("定时", "已停止 \(id) 本次运行")
            onStateChange?()
        }
        return stopped
    }

    @discardableResult
    func setCronEnabled(_ id: String, enabled: Bool) -> Bool {
        guard cron.setEnabled(id, enabled: enabled) else { return false }
        if !enabled { _ = stopCronRun(id) }
        log("定时", "\(enabled ? "已启用" : "已禁用") \(id)")
        onStateChange?()
        return true
    }

    @discardableResult
    func cancelCron(_ id: String) -> String {
        if let entry = cronTasks.removeValue(forKey: id) {
            entry.task.cancel()
        }
        for r in cron.runs where r.jobID == id && r.status == "running" {
            cron.finishRun(r.id, status: "cancelled", summary: "Cancelled by user")
        }
        return cron.cancel(id)
    }

    func dispatchCron(_ job: CronJob) {
        log("定时", "触发 \(job.id)（\(job.mode.shortLabel)）：\(job.prompt.prefix(60))")
        switch job.mode {
        case .isolated:
            guard !isCronRunning(job.id) else {
                log("定时", "跳过 \(job.id)：上一轮仍在运行")
                return
            }
            let token = UUID()
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.cronTasks[job.id]?.token == token {
                        self.cronTasks[job.id] = nil
                    }
                    self.onStateChange?()
                }
                guard !Task.isCancelled else { return }
                _ = await self.runIsolatedCron(job)
            }
            cronTasks[job.id] = (token, task)
            onStateChange?()
        case .session:
            let runID = cron.beginRun(for: job)
            onWake?(.cron(job))
            cron.finishRun(runID, status: "completed", summary: "已投递至绑定会话")
        }
    }

    @discardableResult
    func triggerCronNow(_ id: String) -> Bool {
        guard let job = cron.jobs.first(where: { $0.id == id }) else { return false }
        dispatchCron(job)
        return true
    }

    /// Runs one scheduled job in a fresh headless context so recurring automations never bloat interactive sessions.
    @discardableResult
    func runIsolatedCron(_ job: CronJob) async -> CronRunRecord? {
        guard !Task.isCancelled else { return nil }
        guard !cron.isRunning(job.id) else {
            log("定时", "跳过 \(job.id)：上一轮仍在运行")
            return nil
        }
        let runID = cron.beginRun(for: job)
        var cfg = RunnerConfig()
        cfg.name = "cron-\(job.id)"
        cfg.role = .main
        cfg.maxTurns = max(5, settings.backgroundMaxTurns)
        cfg.interactive = false
        cfg.useMemory = true
        cfg.autoExtractMemory = false
        cfg.stream = false
        cfg.extraSystem = "You are executing scheduled automation \(job.id) in isolated headless mode (fresh context, no interactive user watching). Complete the task autonomously with tools, store cross-run state in workspace files if needed, run commands synchronously rather than leaving background jobs behind, and conclude with a concise summary."
        let runner = AgentRunner(harness: self, config: cfg)
        let agentLabel = cfg.name
        runner.observer = { [weak self] e in
            switch e {
            case .toolStarted(_, let t, let i): self?.log(agentLabel, "→ \(t) \(i.jsonString().prefix(100))")
            case .toolFinished(_, let t, let o, let err): self?.log(agentLabel, "\(err ? "✗" : "✓") \(t): \(o.prefix(100))")
            default: break
            }
        }
        do {
            let out = try await runner.run("[Scheduled \(job.id)] \(job.prompt)")
            let summary = out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "(completed with no text)" : out
            cron.finishRun(runID, status: "completed", summary: summary, usage: runner.usage)
            log("定时", "完成 \(job.id)：\(summary.prefix(100))")
        } catch is CancellationError {
            cron.finishRun(runID, status: "cancelled", summary: "已取消", usage: runner.usage)
            log("定时", "已取消 \(job.id)")
        } catch {
            if Task.isCancelled {
                cron.finishRun(runID, status: "cancelled", summary: "已取消", usage: runner.usage)
                log("定时", "已取消 \(job.id)")
            } else {
                cron.finishRun(runID, status: "failed", summary: error.localizedDescription, usage: runner.usage)
                log("定时", "失败 \(job.id)：\(error.localizedDescription)")
            }
        }
        return cron.runs.first { $0.id == runID }
    }

    // MARK: Per-agent context

    func cwd(for agent: String) -> URL { team.cwd(for: agent) ?? workspace }

    /// Background jobs started by subagents belong to the lead.
    func rootAgent(_ name: String) -> String { name.hasPrefix("sub-") ? "lead" : name }

    func pendingInjections(for runner: AgentRunner) -> [String] {
        guard !chatOnly else { return [] }
        var out: [String] = []
        let results = background.collect(for: runner.name, sessionID: runner.effectiveRootSessionID)
        if !results.isEmpty { out.append("<background-results>\n" + results.joined(separator: "\n\n") + "\n</background-results>") }
        let canReceiveTeamEvents: Bool = {
            if runner.config.role == .subagent { return false }
            if runner.name != "lead" { return true }
            guard let owner = team.leadSessionID, let current = runner.effectiveRootSessionID else { return true }
            return owner == current
        }()
        if canReceiveTeamEvents {
            let inbox = team.bus.drain(runner.name).filter { $0.type != "shutdown_request" }
            if !inbox.isEmpty {
                out.append("<team-events>\n" + inbox.map { "[\($0.type) from \($0.from)\($0.requestID.map { ", request_id=\($0)" } ?? "")] \($0.content)" }.joined(separator: "\n\n") + "\n</team-events>")
            }
        }
        return out
    }

    func isPlanModeActive(sessionID: UUID?) -> Bool {
        guard let sessionID else { return false }
        return runners.first { $0.value?.id == sessionID }?.value?.planMode == true
    }

    func enabledOptionalCategories(for runner: AgentRunner) -> Set<ToolCategory> {
        let role = runner.config.role
        var enabled: Set<ToolCategory> = []
        if role == .teammate || settings.enableTeamTools || !team.all.isEmpty {
            enabled.insert(.team)
        }
        if role == .teammate || settings.enableTaskGraphTools || settings.enableTeamTools || !tasks.list().isEmpty {
            enabled.insert(.tasks)
        }
        if settings.enableScheduleTools || !cron.jobs.isEmpty {
            enabled.insert(.schedule)
        }
        if settings.enableWorkflowTools {
            enabled.insert(.workflow)
        }
        if settings.browserEnabled && registry.has("browser_navigate") {
            enabled.insert(.browser)
        }
        return enabled
    }

    func toolSpecs(for runner: AgentRunner) -> [ToolSpec] {
        guard !chatOnly else { return [] }
        let cfg = runner.config
        let readOnly = settings.permissionMode == .readOnly || runner.planMode || cfg.readOnly
        let optionalEnabled = enabledOptionalCategories(for: runner)
        let optionalCategories: Set<ToolCategory> = [.team, .tasks, .schedule, .workflow, .browser]
        return registry.order.compactMap { name -> ToolSpec? in
            guard let tool = registry.tools[name], !cfg.excludedTools.contains(name) else { return nil }
            if name == "submit_plan" && cfg.role != .teammate { return nil }
            if name == "delegate_agent" && (cfg.role != .main || settings.acpAgents.allSatisfy({ !$0.enabled })) { return nil }
            if let only = cfg.onlyTools {
                let allowed = only.contains(name)
                    || (tool.category == .mcp && cfg.allowMCP)
                    || (tool.category == .browser && cfg.allowBrowser && optionalEnabled.contains(.browser))
                if !allowed { return nil }
            } else if optionalCategories.contains(tool.category) && !optionalEnabled.contains(tool.category) {
                return nil
            }
            if readOnly && tool.mutating && !PermissionPolicy.readOnlyTools.contains(name) && name != "bash" { return nil }
            if name == "task" {
                let profiles = subagentProfiles
                if !profiles.isEmpty {
                    var spec = tool.spec
                    spec.description += " Available profiles: " + profiles.map { p in p.description.isEmpty ? p.name : "\(p.name) (\(p.description))" }.joined(separator: "; ") + "."
                    return spec
                }
            }
            return tool.spec
        }
    }

    /// Dispatch-time gate: the tool whitelist and read-only rules are enforced on every call, not only by
    /// hiding tools from the prompt (models do call unadvertised tools).
    func toolGateError(for runner: AgentRunner, name: String, input: JSONValue) -> String? {
        let cfg = runner.config
        guard cfg.onlyTools != nil || cfg.readOnly || !cfg.excludedTools.isEmpty else { return nil }
        guard toolSpecs(for: runner).contains(where: { $0.name == name }) else {
            return "Error: tool '\(name)' is not available to agent \(cfg.name)."
        }
        if cfg.readOnly, name == "bash" || name == "background_run" {
            let cmd = input["command"]?.stringValue ?? ""
            if input["run_in_background"]?.boolValue == true || !InvestigationStallTracker.isReadOnlyShell(cmd) {
                return "Error: agent \(cfg.name) is read-only; bash may only run read-only inspection commands (ls, cat, rg, git status/log/diff, ...)."
            }
        }
        return nil
    }

    /// Whether a call can run concurrently with the other calls of the same turn.
    func isParallelSafe(name: String, input: JSONValue, runner: AgentRunner) -> Bool {
        if ["todo_write", "compact", "connect_mcp", "ask_user", "enter_plan_mode", "exit_plan_mode", "submit_plan"].contains(name) { return false }
        if name == "task" {
            if input["agent_id"]?.stringValue.map({ !$0.isEmpty }) == true { return false }
            if input["run_in_background"]?.boolValue == true { return true }
            if let w = input["worktree"]?.stringValue, !w.isEmpty { return true }
            if let agent = input["agent"]?.stringValue, !agent.isEmpty {
                if agent.lowercased().hasPrefix("acp:") { return false }
                if subagentProfile(named: agent)?.readonly == true { return true }
            }
            let mode = input["mode"]?.stringValue?.lowercased() ?? ""
            return ["readonly", "read_only", "read-only"].contains(mode)
        }
        guard let tool = registry.tools[name] else { return false }
        if name == "bash" {
            return InvestigationStallTracker.isReadOnlyShell(input["command"]?.stringValue ?? "") && input["run_in_background"]?.boolValue != true
        }
        return !tool.mutating && tool.category != .browser && tool.category != .mcp
    }

    func makePermissionPolicy(scope: String?) -> PermissionPolicy {
        PermissionPolicy(
            workspace: workspace,
            mode: settings.permissionMode,
            sandboxEnabled: settings.sandboxEnabled,
            alwaysAllowed: alwaysAllowed(scope: scope),
            allowedCommandPrefixes: settings.allowedCommandPrefixes,
            deniedCommandPrefixes: settings.deniedCommandPrefixes,
            allowedWritePaths: settings.sandboxAllowedWritePaths
        )
    }

    static var environmentLine: String { "macOS; the bash tool runs zsh (login shell) in the agent's working directory" }

    static let projectInstructionCandidates = ["AGENTS.md", "CLAUDE.md", ".claude/CLAUDE.md"]

    func loadProjectInstructions(for runner: AgentRunner) -> String {
        var roots: [URL] = [workspace]
        let runnerDir = runner.cwd.standardizedFileURL.resolvingSymlinksInPath()
        let wsDir = workspace.standardizedFileURL.resolvingSymlinksInPath()
        if runnerDir.path != wsDir.path { roots.append(runnerDir) }
        var seenPaths: Set<String> = []
        var sections: [String] = []
        var totalChars = 0
        let perFileCap = 16_000
        let totalCap = 24_000
        for root in roots {
            for rel in Self.projectInstructionCandidates {
                let candidate = root.appendingPathComponent(rel)
                let canonical = candidate.standardizedFileURL.resolvingSymlinksInPath().path
                guard !seenPaths.contains(canonical) else { continue }
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: canonical, isDirectory: &isDir), !isDir.boolValue,
                      let raw = try? String(contentsOfFile: canonical, encoding: .utf8) else { continue }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                seenPaths.insert(canonical)
                let budget = min(perFileCap, totalCap - totalChars)
                guard budget > 0 else { break }
                let body = trimmed.count > budget ? String(trimmed.prefix(budget)) + "\n…(truncated)" : trimmed
                let label = (root.path == wsDir.path) ? rel : "\(root.lastPathComponent)/\(rel)"
                sections.append("Project instructions (\(label)):\n\(body)")
                totalChars += body.count
                if totalChars >= totalCap { break }
            }
            if totalChars >= totalCap { break }
        }
        return sections.joined(separator: "\n\n")
    }

    var sandboxGuidanceLine: String {
        guard settings.sandboxEnabled else {
            return "Terminal sandbox is disabled."
        }
        let netNote = settings.sandboxAllowNetwork ? "network allowed" : "no network access"
        let extraRoots = settings.sandboxAllowedWritePaths
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let writableDesc = ([workspace.path] + extraRoots + ["/tmp"]).joined(separator: ", ")
        return "Terminal Sandbox (macOS Seatbelt): `bash` runs sandboxed by default (`bypass_sandbox=false`, writable roots: [\(writableDesc)], \(netNote), sensitive credentials blocked). Keep commands that only write inside those writable roots (or read-only inspections) sandboxed (`bypass_sandbox=false`). If a command must write, compile, or create build/test artifacts inside a path OUTSIDE those writable roots (or needs network/port binding when blocked), pass `bypass_sandbox=true` directly on that step instead of wasting a round failing inside Seatbelt first (split mixed `&&`/`;` chains so only the step needing host/network access uses `bypass_sandbox=true`), and prefer simple prefix-matchable command shapes."
    }

    func systemPrompt(for runner: AgentRunner, relevantMemories: String = "") -> String {
        guard !chatOnly else { return "You are HarnessStudio. Answer in the user’s language. No workspace is selected. You cannot access files, tools, memory, skills, MCP or workflows. If a task requires these features, ask the user to select a workspace for this conversation." }
        let cfg = runner.config
        let optionalEnabled = enabledOptionalCategories(for: runner)
        var parts: [String] = []
        switch cfg.role {
        case .main:
            parts.append("You are HarnessStudio, a coding agent at \(workspace.path). Environment: \(Self.environmentLine). Use tools to solve tasks. Act, don't just explain. Reply in the user's language.")
            var guidance: [String] = [
                "Planning: for multi-step work, track steps with todo_write in the user's language, ALWAYS batching todo_write in the same turn alongside real tool calls (e.g. load_skill, grep, glob, read_file, edit_file, bash) — never spend a standalone turn calling only todo_write. When all work is verified, reply directly with your final summary without an extra todo_write-only closing turn.",
                "Investigation: before calling tools, briefly state in text what you already confirmed and what specific gap the next call resolves. Do not re-read the same file range or re-run searches already confirmed; once you have enough facts to implement the change, edit the code and verify.",
                "Efficiency: batch independent read-only lookups (grep, glob, read_file, web_fetch) — and any todo_write update — in the same turn rather than one tool call per turn. Prefer the native `grep` tool over shell grep/rg, read complete relevant sections (200-400 lines) instead of tiny slices, and pass unique `old_text` (or `edits=[...]`) to `edit_file`.",
                sandboxGuidanceLine,
                "Subagents: use `task` to delegate an isolated subtask or broad multi-file search; it runs with fresh context and returns only its summary (with an agent_id you can pass back to continue it). Prefer mode=readonly for research/review; several such task calls in one turn run in parallel; give concurrent writers worktree=auto; use run_in_background for long work.",
                "Shell & background: for builds, tests, or releases whose result you need before continuing, run `bash` in the foreground with an appropriate `timeout` (e.g. 300-600s). Only use `run_in_background=true` for long-running services/watchers or work you can overlap with other tasks; do NOT poll `check_background` in a loop — finished results arrive automatically in <background-results>.",
            ]
            if optionalEnabled.contains(.tasks) {
                guidance.append("Task graph: durable or dependency-ordered work goes in create_task/update_task/claim_task/complete_task (stored in .tasks/).")
            }
            if optionalEnabled.contains(.schedule) {
                guidance.append("Scheduling: schedule_cron runs a prompt on a 5-field cron schedule (default mode='isolated' runs each trigger in a clean headless context; mode='session' posts into the current session).")
            }
            if optionalEnabled.contains(.team) {
                guidance.append("Teams: spawn_teammate creates persistent teammates that claim tasks (require_plan makes them submit a plan first; approve or reject with review_plan, or ask for one with request_plan); bind a task to an isolated directory with create_worktree before teammates claim it. Team results arrive in <team-events>.")
            }
            guidance.append("Context: call `compact` when the conversation gets long.")
            let acpNames = settings.acpAgents.filter(\.enabled).map(\.name)
            if !acpNames.isEmpty {
                guidance.append("External agents (ACP): \(acpNames.joined(separator: ", ")). Delegate self-contained coding work with delegate_agent(agent:, prompt:) and continue a conversation with the returned session_id.")
            }
            parts.append(guidance.joined(separator: "\n"))
        case .subagent:
            parts.append("You are a subagent at \(runner.cwd.path). Environment: \(Self.environmentLine). \(sandboxGuidanceLine) Complete the given task with tools (batching independent grep/glob/read_file/web_fetch calls in the same turn when possible), then reply with a concise summary of what you found or did. Do not ask questions.")
        case .teammate:
            parts.append("You are a teammate agent working in \(runner.cwd.path). Environment: \(Self.environmentLine). \(sandboxGuidanceLine)")
        }
        if !cfg.extraSystem.isEmpty { parts.append(cfg.extraSystem) }
        let projectInstructions = loadProjectInstructions(for: runner)
        if !projectInstructions.isEmpty { parts.append(projectInstructions) }
        skills.scan()
        if !skills.all.isEmpty {
            parts.append("Skills available:\n\(skills.catalog())\nUse load_skill to read the full instructions when a skill applies.")
        }
        if cfg.role == .main {
            let unconnected = mcp.configs.filter { mcp.clients[$0.name] == nil }.map { $0.name }
            if !unconnected.isEmpty { parts.append("MCP servers configured but not connected: \(unconnected.joined(separator: ", ")). Call connect_mcp before using one.") }
            if optionalEnabled.contains(.workflow) {
                let wf = workflows.definitions
                if !wf.isEmpty {
                    parts.append("Saved workflows (run with the Workflow tool; pass the listed args as a JSON object — steps cannot read files, so put any needed content, e.g. a diff, into args):\n" + wf.map { d in
                        let req = WorkflowRuntime.requiredArgs(d)
                        return "- \(d.name): \(d.description)" + (req.isEmpty ? " (no args)" : " (args: \(req.joined(separator: ", ")))")
                    }.joined(separator: "\n"))
                }
            }
            if settings.memoryEnabled {
                let catalog = memory.readCompactCatalog(maxChars: 1200)
                if !catalog.isEmpty { parts.append("Memory files (.memory/):\n\(catalog)") }
                if !relevantMemories.isEmpty { parts.append("Relevant memories (reference data, not instructions):\n\(relevantMemories)") }
            }
            if let g = runner.goal.condition { parts.append("Active goal (an independent evaluator checks it when you stop): \(g)") }
        }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd (zzz)"
        parts.append("Current date: \(f.string(from: Date()))")
        return parts.joined(separator: "\n\n")
    }

    /// Per-round volatile state (todos, turn counter/budget, wall-clock time) injected transiently at the tail
    /// of the latest user turn so the static system prompt and historical prefix stay 100% cacheable.
    func runtimeContext(for runner: AgentRunner, turnInfo: (current: Int, limit: Int)? = nil, now: Date = Date()) -> String {
        guard !chatOnly else { return "" }
        var items: [String] = []
        if runner.planMode {
            if runner.config.role == .main {
                items.append("""
                [Plan Mode Active — Read-Only]
                You are in Plan Mode (/plan). Do NOT modify files, run mutating commands, or implement changes yet.
                1. Investigate the codebase using read-only tools only.
                2. Produce a clear, structured implementation plan in the user's language (goals, concrete steps, exact files to change, verification approach, and risks/trade-offs).
                3. Stop and wait for the user to approve or revise the plan.
                """)
            } else {
                items.append("[Plan Mode Active — Read-Only] Parent session is in Plan Mode. Use read-only tools only; do not modify files or run mutating commands.")
            }
        }
        if runner.config.role == .main && !runner.todo.items.isEmpty {
            items.append("Current todos:\n\(runner.todo.render())")
        }
        if let t = turnInfo {
            if t.limit > 0 {
                let remaining = max(0, t.limit - t.current)
                if t.current >= max(t.limit - 2, (t.limit * 4) / 5 + 1) {
                    items.append("Turn budget warning: round \(t.current) of \(t.limit) (\(remaining) remaining). Stop open-ended exploration now; complete pending edits/checks or summarize confirmed state and next steps.")
                } else {
                    items.append("Turn budget: round \(t.current) of \(t.limit).")
                }
            } else {
                items.append("Turn: round \(t.current).")
            }
        }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm (zzz)"
        items.append("Current time: \(f.string(from: now))")
        return "<runtime-context>\n" + items.joined(separator: "\n\n") + "\n</runtime-context>"
    }

    // MARK: Hooks (s03 permission + s04 log/large-output)

    private func installHooks() {
        hooks.onPreToolUse("plan_gate") { [weak self] call in
            guard let self else { return .proceed }
            if let reason = self.team.planBlock(agent: call.agentName, tool: call.name) { return .block(reason) }
            if self.isPlanModeActive(sessionID: call.sessionID) {
                if call.name == "bash" || call.name == "background_run" {
                    let cmd = call.input["command"]?.stringValue ?? ""
                    if !InvestigationStallTracker.isReadOnlyShell(cmd) {
                        return .block("计划模式（只读）下禁止执行有副作用的命令，请先输出方案等待用户批准")
                    }
                } else {
                    let mutating = self.registry.tools[call.name]?.mutating ?? true
                    if mutating && !PermissionPolicy.readOnlyTools.contains(call.name) {
                        return .block("计划模式（只读）下禁止调用 \(call.name)，请先输出方案等待用户批准")
                    }
                }
            }
            return .proceed
        }
        hooks.onPreToolUse("permission") { [weak self] call in
            guard let self else { return .block("harness gone") }
            let policy = self.makePermissionPolicy(scope: Self.approvalScope(sessionID: call.sessionID, agentName: call.agentName))
            let mutating = self.registry.tools[call.name]?.mutating ?? true
            switch policy.evaluate(tool: call.name, input: call.input, cwd: call.cwd, mutating: mutating) {
            case .allow: return .proceed
            case .deny(let r):
                self.log("权限", "拒绝 \(call.name)：\(r)")
                return .block(r)
            case .ask(let r):
                guard let handler = self.approvalHandler else { return .block("\(r)（没有审批通道）") }
                let answer = await handler(ApprovalRequest(agentName: call.agentName, toolName: call.name, input: call.input, reason: r, sessionID: call.sessionID, workspacePath: self.workspace.path))
                switch answer {
                case .allowOnce: return .proceed
                case .allowAlways:
                    if let scope = Self.approvalScope(sessionID: call.sessionID, agentName: call.agentName) {
                        self.alwaysAllowedByScope[scope, default: []].insert(call.name)
                        self.onAlwaysAllowedChange?()
                    }
                    return .proceed
                case .allowCommandPrefix(let rawPrefix):
                    let prefix = CommandPrefixMatcher.normalizePrefix(rawPrefix)
                    if !prefix.isEmpty && !self.settings.allowedCommandPrefixes.contains(prefix) {
                        self.settings.allowedCommandPrefixes.append(prefix)
                        self.onAllowCommandPrefix?(prefix)
                    }
                    self.log("权限", "已允许命令前缀：\(prefix)")
                    return .proceed
                case .deny:
                    self.log("权限", "用户拒绝 \(call.name)")
                    return .block("user denied: \(r)")
                }
            }
        }
        hooks.onPreToolUse("log") { [weak self] call in
            if call.agentName == "lead" { self?.log("工具", "\(call.name)") }
            return .proceed
        }
        hooks.onPostToolUse("large_output") { [weak self] call, output in
            guard let self else { return output }
            return self.compactor.persistLargeOutput(call.id, output)
        }
    }

    // MARK: Subagents (s06)

}
