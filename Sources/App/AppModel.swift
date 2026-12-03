import AppKit
import Foundation
import SwiftUI

struct AppConfig: Codable {
    var profiles: [ProviderProfile] = []
    var selectedProfileID: UUID?
    var evaluatorProfileID: UUID?
    var settings = HarnessSettings()
    var workspacePath: String = AppPaths.defaultWorkspace.path
    var mcpServers: [MCPServerConfig] = []
}

struct SessionRecord: Codable, Identifiable {
    var id = UUID()
    var title: String = "新会话"
    var createdAt = Date()
    var updatedAt = Date()
    var messages: [ChatMessage] = []
    var todos: [TodoItem] = []
    var goal: String?
    var usage = TokenUsage()
    var notices: [ChatNotice] = []
}

/// What the user submits from the composer: text plus attached images.
struct UserInput {
    var text: String
    var images: [ImageRef] = []
}

struct ChatNotice: Codable, Identifiable, Equatable {
    var id = UUID()
    var date = Date()
    var text: String
}

struct PendingApproval: Identifiable {
    let request: ApprovalRequest
    let continuation: CheckedContinuation<ApprovalAnswer, Never>
    var id: UUID { request.id }
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case plan, tasks, memory, skills, mcp, schedule, background, team, workflow, approvals, activity
    var id: String { rawValue }
    var title: String {
        switch self {
        case .plan: return "计划"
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

@MainActor
final class AppModel: ObservableObject {
    nonisolated static var defaultSupportDir: URL { AppPaths.defaultSupportDir }
    let supportDir: URL

    @Published var config: AppConfig
    @Published var sessions: [SessionController] = []
    @Published var selectedSessionID: UUID?
    @Published var pendingApprovals: [PendingApproval] = []
    @Published var activity: [ActivityEntry] = []
    @Published var inspectorTab: InspectorTab = .plan
    @Published var showInspector = true
    @Published var stateVersion = 0
    @Published var lastError: String?
    private(set) var harness: Harness!

    var configURL: URL { supportDir.appendingPathComponent("config.json") }
    var sessionsDir: URL { supportDir.appendingPathComponent("sessions", isDirectory: true) }
    /// Attached images, stored by content hash and shared by all sessions.
    var attachmentsDir: URL { supportDir.appendingPathComponent("attachments", isDirectory: true) }
    var hooksURL: URL { supportDir.appendingPathComponent("hooks.json") }
    var pendingPlanCount: Int { harness.team.pendingPlans.count }
    var globalSkillsDir: URL { supportDir.appendingPathComponent("skills", isDirectory: true) }

    init(supportDir: URL = AppModel.defaultSupportDir) {
        if supportDir.standardizedFileURL.path == AppPaths.defaultSupportDir.standardizedFileURL.path {
            _ = AppPaths.migrateLegacySupportIfNeeded()
        }
        self.supportDir = supportDir
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: supportDir.appendingPathComponent("config.json")),
           let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) {
            config = cfg
        } else {
            config = AppConfig()
            config.profiles = [ProviderProfile.presets[0], ProviderProfile.presets[6]]
            config.selectedProfileID = config.profiles.first?.id
        }
        try? FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: globalSkillsDir, withIntermediateDirectories: true)
        rebuildHarness()
        loadSessions()
        if sessions.isEmpty { newSession() }
        selectedSessionID = selectedSessionID ?? sessions.first?.id
    }

    // MARK: Config

    func saveConfig() {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? e.encode(config).write(to: configURL, options: .atomic)
    }

    var selectedProfile: ProviderProfile? { config.profiles.first { $0.id == config.selectedProfileID } ?? config.profiles.first }

    func makeProvider(_ p: ProviderProfile?) -> ModelProvider? {
        guard let p else { return nil }
        return HTTPModelProvider(profile: p.normalized(), apiKey: KeychainStore.load(account: p.id.uuidString) ?? "")
    }

    /// Used by offscreen snapshot checks to drive the UI with a scripted model.
    var providerOverride: ModelProvider?

    func applyProvider() {
        harness.provider = providerOverride ?? makeProvider(selectedProfile)
        harness.evaluatorProvider = config.evaluatorProfileID.flatMap { id in makeProvider(config.profiles.first { $0.id == id }) }
    }

    func selectProfile(_ id: UUID) {
        config.selectedProfileID = id
        saveConfig()
        applyProvider()
    }

    func updateSettings(_ s: HarnessSettings) {
        config.settings = s
        harness.settings = s
        saveConfig()
        bump()
    }

    func setWorkspace(_ url: URL) {
        guard url.path != config.workspacePath else { return }
        guard !sessions.contains(where: { $0.isRunning }) else { lastError = "有会话正在运行，请先停止"; return }
        config.workspacePath = url.path
        saveConfig()
        rebuildHarness()
        for s in sessions { s.attach(harness: harness) }
    }

    func setMCPServers(_ servers: [MCPServerConfig]) {
        config.mcpServers = servers
        harness.mcp.configs = servers
        saveConfig()
        bump()
    }

    func bump() { stateVersion &+= 1 }

    func rebuildHarness() {
        harness?.shutdown()
        let ws = URL(fileURLWithPath: config.workspacePath)
        let h = Harness(workspace: ws, settings: config.settings, extraSkillDirs: [globalSkillsDir], hooksConfigURL: hooksURL)
        h.mcp.configs = config.mcpServers
        h.approvalHandler = { [weak self] req in
            guard let self else { return .deny }
            return await self.requestApproval(req)
        }
        h.onActivity = { [weak self] e in
            guard let self else { return }
            self.activity.append(e)
            if self.activity.count > 1000 { self.activity.removeFirst(self.activity.count - 1000) }
        }
        h.onStateChange = { [weak self] in self?.bump() }
        h.onWake = { [weak self] reason in self?.handleWake(reason) }
        harness = h
        applyProvider()
        h.cron.start()
        activity = []
        for cfg in config.mcpServers where cfg.autoConnect {
            Task { await h.mcp.connect(cfg.name) }
        }
        bump()
    }

    // MARK: Approvals

    func requestApproval(_ req: ApprovalRequest) async -> ApprovalAnswer {
        NSApp.requestUserAttention(.informationalRequest)
        return await withCheckedContinuation { cont in
            pendingApprovals.append(PendingApproval(request: req, continuation: cont))
        }
    }

    func resolveApproval(_ id: UUID, _ answer: ApprovalAnswer) {
        guard let i = pendingApprovals.firstIndex(where: { $0.id == id }) else { return }
        let p = pendingApprovals.remove(at: i)
        p.continuation.resume(returning: answer)
    }

    func denyAllApprovals() {
        let all = pendingApprovals
        pendingApprovals = []
        for p in all { p.continuation.resume(returning: .deny) }
    }

    // MARK: Sessions

    var selectedSession: SessionController? { sessions.first { $0.id == selectedSessionID } }

    func loadSessions() {
        let d = JSONDecoder()
        let files = (try? FileManager.default.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil)) ?? []
        let records = files.filter { $0.pathExtension == "json" }.compactMap { try? d.decode(SessionRecord.self, from: Data(contentsOf: $0)) }
        sessions = records.sorted { $0.updatedAt > $1.updatedAt }.map { SessionController(record: $0, app: self) }
    }

    @discardableResult
    func newSession(title: String = "新会话") -> SessionController {
        var r = SessionRecord()
        r.title = title
        let s = SessionController(record: r, app: self)
        sessions.insert(s, at: 0)
        selectedSessionID = s.id
        s.save()
        return s
    }

    func deleteSession(_ id: UUID) {
        guard let s = sessions.first(where: { $0.id == id }) else { return }
        s.stop()
        try? FileManager.default.removeItem(at: sessionsDir.appendingPathComponent("\(id.uuidString).json"))
        sessions.removeAll { $0.id == id }
        let stillUsed = Set(sessions.flatMap { $0.record.messages.flatMap { $0.images.map(\.path) } })
        for path in Set(s.record.messages.flatMap { $0.images.map(\.path) }).subtracting(stillUsed)
        where PathTools.isInside(URL(fileURLWithPath: path), root: attachmentsDir) {
            try? FileManager.default.removeItem(atPath: path)
        }
        if selectedSessionID == id { selectedSessionID = sessions.first?.id }
        if sessions.isEmpty { newSession() }
    }

    func duplicateSession(_ id: UUID) {
        guard let s = sessions.first(where: { $0.id == id }) else { return }
        var r = s.record
        r.id = UUID(); r.title = s.record.title + " 副本"; r.createdAt = Date(); r.updatedAt = Date()
        let c = SessionController(record: r, app: self)
        sessions.insert(c, at: 0)
        selectedSessionID = c.id
        c.save()
    }

    private func handleWake(_ reason: WakeReason) {
        switch reason {
        case .cron(let job):
            let target = selectedSession ?? newSession(title: "定时任务")
            target.enqueue("[Scheduled \(job.id)] \(job.prompt)")
        case .background, .team:
            guard let target = selectedSession else { return }
            if !target.isRunning { target.continueRun() }
        }
    }

    func revealWorkspace() { NSWorkspace.shared.open(URL(fileURLWithPath: config.workspacePath)) }
}

/// One chat session: its messages, its runner and live streaming state.
@MainActor
final class SessionController: ObservableObject, Identifiable {
    @Published var record: SessionRecord
    @Published var isRunning = false
    @Published var streamingText = ""
    @Published var streamingThinking = ""
    @Published var liveTools: [String: LiveTool] = [:]
    @Published var queued: [UserInput] = []
    unowned let app: AppModel
    private(set) var runner: AgentRunner
    private var runTask: Task<Void, Never>?

    struct LiveTool: Equatable { var name: String; var input: String; var output: String?; var isError = false }

    let id: UUID

    init(record: SessionRecord, app: AppModel) {
        self.id = record.id
        self.record = record
        self.app = app
        runner = AgentRunner(harness: app.harness, config: RunnerConfig(), messages: record.messages)
        configureRunner()
    }

    private func configureRunner() {
        runner.config.maxTurns = app.config.settings.maxTurns
        runner.todo.set(record.todos)
        if let g = record.goal { try? runner.goal.set(g) }
        runner.goal.onChange = { [weak self] in
            guard let self else { return }
            self.record.goal = self.runner.goal.condition
            self.objectWillChange.send()
        }
        runner.observer = { [weak self] e in self?.handle(e) }
    }

    func attach(harness: Harness) {
        runner = AgentRunner(harness: harness, config: RunnerConfig(), messages: record.messages)
        configureRunner()
    }

    private func handle(_ e: AgentEvent) {
        switch e {
        case .messageAppended(let m):
            record.messages.append(m)
            if m.role == .assistant { streamingText = ""; streamingThinking = "" }
            if record.title == "新会话", m.role == .user, !m.synthetic, !m.isToolResultMessage {
                let title = String(m.text.replacingOccurrences(of: "\n", with: " ").prefix(24))
                record.title = title.isEmpty && !m.images.isEmpty ? "图片" : title
            }
        case .messagesReplaced(let ms):
            record.messages = ms
        case .streamDelta(let d):
            switch d {
            case .text(let t): streamingText += t
            case .thinking(let t): streamingThinking += t
            case .toolStart(let id, let name): liveTools[id] = LiveTool(name: name, input: "")
            case .toolInput(let id, let p): liveTools[id]?.input += p
            }
        case .streamReset:
            streamingText = ""; streamingThinking = ""
        case .toolStarted(let id, let name, let input):
            liveTools[id] = LiveTool(name: name, input: input.jsonString(pretty: true))
        case .toolFinished(let id, let name, let output, let isError):
            liveTools[id] = LiveTool(name: name, input: liveTools[id]?.input ?? "", output: output, isError: isError)
        case .notice(let n):
            record.notices.append(ChatNotice(text: n))
        case .usage(let u):
            record.usage = u
        case .todosChanged(let items):
            record.todos = items
        }
    }

    func save() {
        record.updatedAt = Date()
        record.messages = runner.messages
        let e = JSONEncoder()
        try? e.encode(record).write(to: app.sessionsDir.appendingPathComponent("\(record.id.uuidString).json"), options: .atomic)
    }

    /// Returns false when nothing was accepted, so the composer keeps its draft.
    @discardableResult
    func send(_ text: String, images: [ImageRef] = []) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty || !images.isEmpty else { return false }
        if images.isEmpty && t.hasPrefix("/") && handleCommand(t) { return true }
        if !images.isEmpty, let profile = app.selectedProfile, !profile.acceptsImages {
            record.notices.append(ChatNotice(text: "当前模型 \(profile.model) 不支持图片输入：请换一个支持图片的模型，或在 设置 → 模型 里打开「支持图片输入」"))
            return false
        }
        let input = UserInput(text: t, images: images)
        if isRunning { queued.append(input) } else { start(input) }
        return true
    }

    func enqueue(_ text: String) {
        let input = UserInput(text: text)
        if isRunning { queued.append(input) } else { start(input) }
    }

    func continueRun() { if !isRunning { start(nil) } }

    private func start(_ input: UserInput?) {
        app.applyProvider()
        isRunning = true
        liveTools = [:]
        runTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.runner.run(input?.text, images: input?.images ?? [])
            } catch is CancellationError {
                self.record.notices.append(ChatNotice(text: "已停止"))
            } catch {
                self.record.notices.append(ChatNotice(text: "出错：\(error.localizedDescription)"))
            }
            self.runner.repairDanglingToolUses()
            self.isRunning = false
            self.streamingText = ""
            self.streamingThinking = ""
            self.save()
            self.app.bump()
            if !self.queued.isEmpty { self.start(self.queued.removeFirst()) }
        }
    }

    func stop() {
        queued = []
        runTask?.cancel()
        app.denyAllApprovals()
    }

    /// Slash commands: /goal <condition>, /goal clear, /goal, /compact, /clear, /memory
    func handleCommand(_ t: String) -> Bool {
        let parts = t.split(separator: " ", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        switch parts[0] {
        case "/goal":
            if arg.isEmpty { record.notices.append(ChatNotice(text: runner.goal.status())) }
            else if ["clear", "stop", "off", "reset", "none", "cancel", "清除"].contains(arg.lowercased()) {
                record.notices.append(ChatNotice(text: runner.goal.clear()))
            } else {
                do {
                    try runner.goal.set(arg)
                    record.goal = arg
                    record.notices.append(ChatNotice(text: "🎯 已设定目标：\(arg)"))
                    if !isRunning { start(UserInput(text: "Work toward this goal: \(arg)")) }
                } catch { record.notices.append(ChatNotice(text: error.localizedDescription)) }
            }
            save()
            return true
        case "/compact":
            guard !isRunning else { return true }
            Task { @MainActor in
                let ms = await app.harness.compactor.compactHistory(runner.messages, activeRequest: runner.activeRequest, label: "Manual compact")
                runner.messages = ms
                record.messages = ms
                record.notices.append(ChatNotice(text: "已手动压缩上下文"))
                save()
            }
            return true
        case "/clear":
            guard !isRunning else { return true }
            runner.messages = []
            record.messages = []
            record.notices = []
            liveTools = [:]
            save()
            return true
        default:
            return false
        }
    }

    func setGoal(_ text: String?) {
        if let text, !text.trimmingCharacters(in: .whitespaces).isEmpty {
            try? runner.goal.set(text)
        } else {
            runner.goal.clear()
        }
        record.goal = runner.goal.condition
        save()
    }
}
