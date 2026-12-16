import Foundation

struct TeamMessage: Codable, Equatable, Identifiable {
    var id = UUID()
    var from: String
    var to: String
    var content: String
    var type: String = "message" // message | result | shutdown_request | plan_request | plan_approval_request | plan_approval_response
    var date = Date()
    var requestID: String? = nil
    var approve: Bool? = nil
}

/// s13: a plan a teammate submitted for the lead (or the user) to approve.
struct PlanRequest: Identifiable, Equatable {
    var id: String
    var teammate: String
    var plan: String
    var taskID: String?
    var status: String // pending | approved | rejected | superseded
    var feedback: String = ""
    var date = Date()
}

/// s13: mailboxes. In-memory queues, with an append-only history on disk.
@MainActor
final class MessageBus {
    let directory: URL
    private(set) var inboxes: [String: [TeamMessage]] = [:]
    private(set) var history: [TeamMessage] = []
    var onDeliver: ((TeamMessage) -> Void)?

    init(directory: URL) { self.directory = directory }

    func send(from: String, to: String, content: String, type: String = "message", requestID: String? = nil, approve: Bool? = nil) {
        let m = TeamMessage(from: from, to: to, content: content, type: type, requestID: requestID, approve: approve)
        inboxes[to, default: []].append(m)
        history.append(m)
        if history.count > 500 { history.removeFirst(history.count - 500) }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(MCPNames.normalize(to)).jsonl")
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(m) {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(data); h.write(Data("\n".utf8)); try? h.close()
            } else {
                try? (String(decoding: data, as: UTF8.self) + "\n").write(to: url, atomically: true, encoding: .utf8)
            }
        }
        onDeliver?(m)
    }

    func drain(_ name: String) -> [TeamMessage] {
        let msgs = inboxes[name] ?? []
        inboxes[name] = []
        return msgs
    }

    func count(_ name: String) -> Int { inboxes[name]?.count ?? 0 }
}

struct TeammateInfo: Identifiable, Equatable {
    var id: String { name }
    var name: String
    var role: String
    var status: String // working | idle | waiting_approval | stopped
    var currentTask: String?
    var turns: Int = 0
    var lastResult: String = ""
}

@MainActor
final class Teammate {
    var info: TeammateInfo
    let runner: AgentRunner
    var loop: Task<Void, Never>?
    var shutdownRequested = false
    init(info: TeammateInfo, runner: AgentRunner) { self.info = info; self.runner = runner }
}

@MainActor
final class TeamManager {
    unowned let harness: Harness
    let bus: MessageBus
    private(set) var teammates: [String: Teammate] = [:]
    private(set) var order: [String] = []
    var idleTimeout: TimeInterval = 600
    var pollInterval: TimeInterval = 2
    var onChange: (() -> Void)?
    /// Session that owns the team lead mailbox when multiple sessions exist in one workspace.
    var leadSessionID: UUID? = nil
    /// s13 plan approval: per-teammate gate (not_required | required | pending | approved | rejected).
    private(set) var planGates: [String: String] = [:]
    private(set) var planRequests: [PlanRequest] = []
    private var currentPlanID: [String: String] = [:]

    init(harness: Harness, mailboxDir: URL) {
        self.harness = harness
        self.bus = MessageBus(directory: mailboxDir)
    }

    var worktreesDir: URL { harness.workspace.appendingPathComponent(".worktrees") }
    var all: [TeammateInfo] { order.compactMap { teammates[$0]?.info } }

    static func isValidName(_ n: String) -> Bool { n != "lead" && n.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$"#, options: .regularExpression) != nil }

    static let teammateTools: Set<String> = ["bash", "read_file", "read_image", "write_file", "edit_file", "glob", "grep", "web_fetch", "load_skill", "list_tasks",
                                             "get_task", "claim_task", "complete_task", "send_message", "check_background", "submit_plan"]

    /// Filesystem cwd for an agent: its in-progress task's worktree, else the workspace.
    func cwd(for agent: String) -> URL? {
        guard teammates[agent] != nil, let t = harness.tasks.ownerInProgress(agent), let wt = t.worktree else { return nil }
        let url = worktreesDir.appendingPathComponent(wt)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func spawn(name: String, role: String, prompt: String, requirePlan: Bool = false) -> String {
        guard Self.isValidName(name) else { return "Error: invalid teammate name '\(name)' (letters, digits, - and _)" }
        if let t = teammates[name], t.info.status != "stopped" { return "Error: teammate \(name) already exists (\(t.info.status))" }
        var cfg = RunnerConfig()
        cfg.name = name
        cfg.role = .teammate
        cfg.maxTurns = 50
        cfg.useMemory = false
        cfg.stream = false
        cfg.onlyTools = Self.teammateTools
        cfg.usageCategory = .teammate
        cfg.extraSystem = "You are teammate '\(name)' with role: \(role). The lead coordinates you. Claim ready tasks with claim_task, do the work in your current directory, then complete_task. Report back with send_message(to: \"lead\") when you have results or are blocked. Plan approval: when a message says [Plan required] (or you are told to plan first), call submit_plan with your plan and then stop and wait; bash, write_file and edit_file are blocked until a message says [Plan approved]. If the plan is rejected, revise it and submit again."
        invalidatePlans(for: name)
        planGates[name] = requirePlan ? "required" : "not_required"
        let prompt = requirePlan ? prompt + "\n\n[Plan required] Submit a plan with submit_plan and wait for the lead's approval before changing files or running commands." : prompt
        let runner = AgentRunner(harness: harness, config: cfg)
        runner.observer = { [weak self] e in self?.relay(name, e) }
        let mate = Teammate(info: TeammateInfo(name: name, role: role, status: "working"), runner: runner)
        teammates[name] = mate
        if !order.contains(name) { order.append(name) }
        onChange?()
        mate.loop = Task { @MainActor [weak self] in await self?.lifecycle(mate, firstPrompt: prompt) }
        harness.log("团队", "已创建队友 \(name)（\(role)）")
        return "Spawned teammate \(name) (\(role))"
    }

    private func relay(_ name: String, _ e: AgentEvent) {
        switch e {
        case .toolStarted(_, let tool, let input):
            harness.log(name, "→ \(tool) \(input.jsonString().prefix(120))")
        case .toolFinished(_, let tool, let output, let err):
            harness.log(name, "\(err ? "✗" : "✓") \(tool): \(output.prefix(120))")
        case .notice(let n): harness.log(name, n)
        case .usageRecorded(let entry): harness.onSessionUsage?(leadSessionID, entry)
        default: break
        }
    }

    private func setStatus(_ m: Teammate, _ s: String, task: String? = nil) {
        m.info.status = s
        m.info.currentTask = task ?? harness.tasks.ownerInProgress(m.info.name)?.id
        onChange?()
    }

    private func work(_ m: Teammate, _ prompt: String) async {
        setStatus(m, "working")
        do {
            let text = try await m.runner.run(prompt)
            m.info.turns += 1
            m.info.lastResult = text
            // A pending plan was already sent to the lead; don't bury it under a generic result.
            if gate(m.info.name) != "pending" {
                bus.send(from: m.info.name, to: "lead", content: text.isEmpty ? "(finished a work turn)" : text, type: "result")
            }
        } catch is CancellationError {
        } catch {
            bus.send(from: m.info.name, to: "lead", content: "Error: \(error.localizedDescription)", type: "result")
        }
    }

    private func lifecycle(_ m: Teammate, firstPrompt: String) async {
        await work(m, firstPrompt)
        releaseFinishedAssignment(m.info.name)
        var idleSince = Date()
        var nudged: Set<String> = []
        while !Task.isCancelled && !m.shutdownRequested {
            let waiting = gate(m.info.name) == "pending"
            setStatus(m, waiting ? "waiting_approval" : "idle")
            let inbox = bus.drain(m.info.name)
            if inbox.contains(where: { $0.type == "shutdown_request" }) { break }
            if !inbox.isEmpty {
                let texts = inbox.map { msg -> String in
                    switch msg.type {
                    case "plan_approval_response": return applyPlanResponse(m.info.name, msg)
                    case "plan_request": return "[Plan required] \(msg.content)"
                    default: return "[message from \(msg.from)] \(msg.content)"
                    }
                }
                await work(m, texts.joined(separator: "\n\n"))
                releaseFinishedAssignment(m.info.name)
                idleSince = Date()
                continue
            }
            if gate(m.info.name) == "pending" { idleSince = Date(); try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000)); continue }
            // Auto-claim the next ready, unowned task (resume an owned one first).
            if let owned = harness.tasks.ownerInProgress(m.info.name), !nudged.contains(owned.id) {
                nudged.insert(owned.id)
                await work(m, "Continue your claimed task \(owned.id): \(owned.subject)\n\(owned.description)\nCall complete_task when it is done.")
                releaseFinishedAssignment(m.info.name)
                idleSince = Date()
                continue
            }
            if let next = harness.tasks.list().first(where: { $0.status == "pending" && $0.owner == nil && harness.tasks.canStart($0.id) }) {
                let r = (try? harness.tasks.claim(next.id, owner: m.info.name)) ?? ""
                if r.hasPrefix("Claimed") {
                    harness.log(m.info.name, "自动认领 \(next.id) \(next.subject)")
                    invalidatePlans(for: m.info.name)  // an earlier approval never carries over to a new assignment
                    let planNote = gate(m.info.name) == "required" ? "\n\n[Plan required] Submit a plan with submit_plan and wait for approval before changing files or running commands." : ""
                    await work(m, "You claimed task \(next.id): \(next.subject)\n\(next.description)\nWork in your current directory and call complete_task when done." + planNote)
                    releaseFinishedAssignment(m.info.name)
                    idleSince = Date()
                    continue
                }
            }
            if Date().timeIntervalSince(idleSince) > idleTimeout { harness.log(m.info.name, "空闲超时，退出"); break }
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
        setStatus(m, "stopped")
    }

    // MARK: Plan approval (s13)

    func gate(_ name: String) -> String { planGates[name] ?? "not_required" }
    var pendingPlans: [PlanRequest] { planRequests.filter { $0.status == "pending" } }

    /// Drops any outstanding plan for this teammate; a held approval turns back into "required".
    func invalidatePlans(for name: String) {
        for i in planRequests.indices where planRequests[i].teammate == name && planRequests[i].status == "pending" { planRequests[i].status = "superseded" }
        currentPlanID[name] = nil
        if let g = planGates[name], g != "not_required" { planGates[name] = "required" }
        onChange?()
    }

    /// Once the teammate has no claimed task left, an approved plan has served its purpose.
    private func releaseFinishedAssignment(_ name: String) {
        if gate(name) == "approved", harness.tasks.ownerInProgress(name) == nil { planGates[name] = "not_required"; onChange?() }
    }

    func requestPlan(teammate: String, task: String) -> String {
        guard let m = teammates[teammate], m.info.status != "stopped" else { return "Error: teammate \(teammate) is not active" }
        if gate(teammate) == "pending" { return "Error: \(teammate) already has a plan waiting for review" }
        planGates[teammate] = "required"
        bus.send(from: "lead", to: teammate, content: task, type: "plan_request")
        onChange?()
        return "Plan requested from \(teammate)"
    }

    func submitPlan(from name: String, plan: String) -> String {
        guard teammates[name] != nil else { return "Error: only teammates can submit plans" }
        let text = plan.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "Error: plan is empty" }
        if gate(name) == "pending" { return "A plan is already waiting for review." }
        let id = "plan_" + UUID().uuidString.prefix(8).lowercased()
        planRequests.append(PlanRequest(id: id, teammate: name, plan: text, taskID: harness.tasks.ownerInProgress(name)?.id, status: "pending"))
        if planRequests.count > 200 { planRequests.removeFirst(planRequests.count - 200) }
        planGates[name] = "pending"
        currentPlanID[name] = id
        teammates[name]?.info.status = "waiting_approval"
        bus.send(from: name, to: "lead", content: text, type: "plan_approval_request", requestID: id)
        harness.log("团队", "\(name) 提交了计划 \(id)，等待审批")
        onChange?()
        return "Plan submitted (\(id)). Stop here and wait for the lead's decision."
    }

    func reviewPlan(id: String, approve: Bool, feedback: String = "") -> String {
        guard let i = planRequests.firstIndex(where: { $0.id == id }) else { return "Request \(id) not found" }
        let req = planRequests[i]
        if req.status != "pending" { return "Request \(id) already \(req.status)" }
        guard currentPlanID[req.teammate] == id else { return "Request \(id) is not the current plan" }
        planRequests[i].status = approve ? "approved" : "rejected"
        let note = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        planRequests[i].feedback = note
        let content = note.isEmpty ? (approve ? "Plan approved." : "Revise the plan and submit it again.") : note
        bus.send(from: "lead", to: req.teammate, content: content, type: "plan_approval_response", requestID: id, approve: approve)
        harness.log("团队", "计划 \(id)（\(req.teammate)）已\(approve ? "批准" : "驳回")")
        onChange?()
        return "Plan \(approve ? "approved" : "rejected") (\(id))"
    }

    /// Teammate side: accept only the lead's answer to the teammate's current plan.
    private func applyPlanResponse(_ name: String, _ msg: TeamMessage) -> String {
        guard msg.from == "lead", msg.to == name, let rid = msg.requestID, currentPlanID[name] == rid,
              let req = planRequests.first(where: { $0.id == rid }), req.teammate == name,
              req.status == "approved" || req.status == "rejected", msg.approve == (req.status == "approved") else {
            return "[Ignored plan response: request mismatch]"
        }
        planGates[name] = req.status
        currentPlanID[name] = nil
        onChange?()
        return "[Plan \(req.status)] \(msg.content)"
    }

    /// PreToolUse gate: a teammate may not change the workspace or complete its task without an approved plan.
    func planBlock(agent: String, tool: String) -> String? {
        guard teammates[agent] != nil else { return nil }
        let g = gate(agent)
        if ["bash", "write_file", "edit_file"].contains(tool), g != "not_required", g != "approved" {
            return "plan status is \(g). Submit a plan with submit_plan and wait for approval before changing the workspace."
        }
        if tool == "complete_task", ["required", "pending", "rejected"].contains(g) {
            return "cannot complete the task while plan status is \(g)"
        }
        return nil
    }

    func requestShutdown(_ name: String) -> String {
        guard let m = teammates[name] else { return "Error: no teammate \(name)" }
        m.shutdownRequested = true
        bus.send(from: "lead", to: name, content: "Please shut down.", type: "shutdown_request")
        return "Shutdown requested for \(name)"
    }

    func stopAll() {
        for m in teammates.values { m.shutdownRequested = true; m.loop?.cancel(); m.info.status = "stopped" }
        onChange?()
    }

    func render() -> String {
        all.isEmpty ? "No teammates." : all.map { "\($0.name) (\($0.role)): \($0.status)\($0.currentTask.map { " task=\($0)" } ?? "")\(gate($0.name) == "not_required" ? "" : " plan=\(gate($0.name))")" }.joined(separator: "\n")
    }

    // MARK: Worktrees

    func git(_ args: [String], cwd: URL) async -> (Bool, String) {
        let cmd = (["git"] + args.map(MCPStdioClient.shellQuote)).joined(separator: " ")
        let r = await ShellRunner.run(cmd, cwd: cwd, timeout: 60)
        return (r.exitCode == 0, r.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func createWorktree(name: String, taskID: String) async -> String {
        guard name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#, options: .regularExpression) != nil else { return "Error: invalid worktree name" }
        guard var task = try? harness.tasks.load(taskID) else { return "Error: Task \(taskID) not found" }
        if task.status != "pending" || task.owner != nil { return "Error: Task \(taskID) must be pending and unowned" }
        if let w = task.worktree { return "Error: Task \(taskID) already uses worktree '\(w)'" }
        if harness.tasks.list().contains(where: { $0.worktree == name && $0.id != taskID }) { return "Error: Worktree '\(name)' is already bound to another task" }
        let (created, note) = await createIsolatedDirectory(name: name, allowPlainDirectory: true)
        guard let path = created else { return "Error: \(note)" }
        task.worktree = name
        try? harness.tasks.save(task)
        return "Created worktree \(name) at \(path.path) (\(note)) bound to \(taskID)"
    }

    /// Create `.worktrees/<name>`: a git worktree on branch wt/<name> when the workspace is a git
    /// repository root, otherwise (only if allowed) an empty plain directory. Returns (url, note-or-error).
    func createIsolatedDirectory(name: String, allowPlainDirectory: Bool) async -> (URL?, String) {
        guard name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#, options: .regularExpression) != nil else { return (nil, "invalid worktree name") }
        let path = worktreesDir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: path.path) { return (nil, "Worktree path already exists: \(path.path)") }
        try? FileManager.default.createDirectory(at: worktreesDir, withIntermediateDirectories: true)
        let (isRepo, root) = await git(["rev-parse", "--show-toplevel"], cwd: harness.workspace)
        if isRepo && URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path == harness.workspace.standardizedFileURL.resolvingSymlinksInPath().path {
            let (ok, out) = await git(["worktree", "add", "-b", "wt/\(name)", path.path, "HEAD"], cwd: harness.workspace)
            if !ok { return (nil, "git worktree add failed: \(out)") }
            return (path, "git worktree on branch wt/\(name)")
        }
        guard allowPlainDirectory else { return (nil, "worktree isolation needs the workspace to be a git repository root") }
        do { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) } catch { return (nil, error.localizedDescription) }
        return (path, "plain directory (workspace is not a git repository root)")
    }

    func removeWorktree(name: String, discard: Bool) async -> String {
        let path = worktreesDir.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: path.path) else { return "Error: worktree \(name) not found" }
        if let t = harness.tasks.list().first(where: { $0.worktree == name }), t.status == "in_progress" {
            return "Error: worktree \(name) is in use by \(t.id)"
        }
        let (isRepo, _) = await git(["rev-parse", "--is-inside-work-tree"], cwd: path)
        if isRepo {
            let (_, status) = await git(["status", "--porcelain"], cwd: path)
            if !status.isEmpty && !discard { return "Error: worktree \(name) has uncommitted changes; pass discard_changes=true to remove anyway" }
            let (ok, out) = await git(["worktree", "remove"] + (discard ? ["--force"] : []) + [path.path], cwd: harness.workspace)
            if !ok { return "Error: \(out)" }
        } else {
            if (try? FileManager.default.contentsOfDirectory(atPath: path.path))?.isEmpty == false && !discard {
                return "Error: worktree \(name) is not empty; pass discard_changes=true to remove anyway"
            }
            try? FileManager.default.removeItem(at: path)
        }
        for var t in harness.tasks.list() where t.worktree == name { t.worktree = nil; try? harness.tasks.save(t) }
        return "Removed worktree \(name)"
    }
}
