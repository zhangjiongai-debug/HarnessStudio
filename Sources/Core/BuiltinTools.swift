import Foundation

extension Harness {
    func registerBuiltinTools() {
        let r = registry

        // s01/s02 core tools
        r.register("bash", "Run a shell command (zsh). Runs inside the macOS Seatbelt sandbox by default (writable: workspace, configured allowed write paths, and /tmp). Keep commands inside writable roots (or read-only host inspections) sandboxed (bypass_sandbox=false); if a command must write, compile, or build artifacts inside a directory outside those writable roots (or requires network when disabled), set bypass_sandbox=true directly rather than failing inside Seatbelt first. For builds, tests, or releases whose result you need before continuing, run in foreground with an adequate timeout (e.g. 300-600s). Only set run_in_background=true for long-running servers/watchers or work you do not need to wait on immediately.",
                   schema: Schema.object([
                       "command": Schema.string(),
                       "bypass_sandbox": Schema.boolean("Set true ONLY when network access, port binding, or host paths outside workspace are required (requests approval in ask mode). Default false."),
                       "run_in_background": Schema.boolean("Run asynchronously in background (for daemons/watchers or fire-and-forget tasks; for builds/tests you need to wait on, run in foreground with a larger timeout instead)"),
                       "timeout": Schema.integer("Seconds, default 120 (use 300-600 for slow builds/tests/releases)"),
                   ], required: ["command"]),
                   category: .core, mutating: true) { [weak self] input, ctx in
            guard let self else { return "Error: harness gone" }
            guard let cmd = input["command"]?.stringValue, !cmd.isEmpty else { return "Error: command is required" }
            let bypass = input["bypass_sandbox"]?.boolValue ?? false
            let sandbox = self.sandboxConfig(for: ctx.cwd, bypass: bypass)
            if input["run_in_background"]?.boolValue == true {
                let owner = ctx.rootAgentName ?? self.rootAgent(ctx.agentName)
                let id = self.background.start(command: cmd, cwd: ctx.cwd, agentName: owner, sessionID: ctx.rootSessionID, sandbox: sandbox)
                return "Started background job \(id). Do not poll repeatedly with check_background — its result will be delivered automatically in <background-results> when it finishes."
            }
            let timeout = TimeInterval(min(max(input["timeout"]?.intValue ?? 120, 1), 1800))
            let trackFiles = self.settings.checkpointsEnabled && !InvestigationStallTracker.isReadOnlyShell(cmd)
            let beforeTree = trackFiles ? self.checkpoints.captureWorkspaceTree() : [:]
            let result = await ShellRunner.run(cmd, cwd: ctx.cwd, timeout: timeout, sandbox: sandbox)
            if trackFiles {
                _ = self.checkpoints.recordWorkspaceMutation(
                    beforeTree: beforeTree,
                    sessionID: ctx.rootSessionID ?? ctx.sessionID,
                    anchorMessageCount: self.anchorMessageCount(for: ctx),
                    agentName: ctx.agentName,
                    toolName: "bash",
                    commandPreview: cmd
                )
            }
            return ShellRunner.format(result, timeout: timeout)
        }

        r.register("read_file", "Read UTF-8 text file contents (optionally a line window). For images, use read_image.",
                   schema: Schema.object(["path": Schema.string(), "limit": Schema.integer("Max lines"), "offset": Schema.integer("1-based start line")], required: ["path"])) { [weak self] input, ctx in
            guard let p = input["path"]?.stringValue else { return "Error: path is required" }
            let url = PathTools.resolve(p, cwd: ctx.cwd)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                return "Error: '\(p)' is a directory, not a file"
            }
            guard let data = FileManager.default.contents(atPath: url.path) else { return "Error: cannot read \(p)" }
            if ImageStore.isImageFile(url) || ImageStore.isDecodableImage(data) {
                return "Error: '\(p)' is a binary image file (\(data.count) bytes). Use read_image to inspect images."
            }
            if data.prefix(8192).contains(0) || String(data: data, encoding: .utf8) == nil {
                return "Error: '\(p)' is a binary or non-UTF-8 file (\(data.count) bytes) and cannot be read as text."
            }
            self?.recordFileObserved(url, agent: ctx.agentName)
            let text = String(data: data, encoding: .utf8)!
            let allLines = text.components(separatedBy: "\n")
            let totalLines = allLines.count
            let offset = max((input["offset"]?.intValue ?? 1) - 1, 0)
            var lines = offset > 0 ? Array(allLines.dropFirst(offset)) : allLines
            if let limit = input["limit"]?.intValue, limit > 0 {
                if limit < lines.count {
                    let more = lines.count - limit
                    lines = Array(lines.prefix(limit)) + ["... (\(more) more lines)"]
                }
            } else if lines.count > 400 {
                let defaultPreviewLines = 300
                let more = lines.count - defaultPreviewLines
                lines = Array(lines.prefix(defaultPreviewLines)) + [
                    "... (\(more) more lines; total \(totalLines) lines. Use grep to locate symbols or pass offset/limit to read specific sections.)"
                ]
            }
            let out = lines.joined(separator: "\n")
            return out.count > 100_000 ? String(out.prefix(100_000)) + "\n…(truncated)" : out
        }

        r.registerRich("read_image", "Read an image file (PNG, JPEG, WebP, GIF, HEIC, TIFF, BMP) and attach it for visual inspection.",
                       schema: Schema.object(["path": Schema.string("Path to the image file")], required: ["path"])) { [weak self] input, ctx in
            guard let self else { return .error("harness gone") }
            guard let p = input["path"]?.stringValue, !p.isEmpty else { return .error("path is required") }
            if let hp = self.provider as? HTTPModelProvider, !hp.profile.acceptsImages {
                return .error("current model '\(hp.profile.model)' does not support image input")
            }
            let url = PathTools.resolve(p, cwd: ctx.cwd)
            guard let data = FileManager.default.contents(atPath: url.path) else { return .error("cannot read \(p)") }
            let storeDir = self.workspace.appendingPathComponent(".task_outputs/images")
            do {
                let ref = try ImageStore.ingest(data, into: storeDir)
                return ToolOutput(text: "Loaded image \(p) (\(ref.mediaType), \(ref.width)×\(ref.height) px).", images: [ref], isError: false)
            } catch {
                return .error("cannot decode image '\(p)': \(error.localizedDescription)")
            }
        }

        r.register("write_file", "Write content to a file (creates parent directories).",
                   schema: Schema.object(["path": Schema.string(), "content": Schema.string()], required: ["path", "content"]),
                   mutating: true) { [weak self] input, ctx in
            guard let p = input["path"]?.stringValue, let content = input["content"]?.stringValue else { return "Error: path and content are required" }
            let url = PathTools.resolve(p, cwd: ctx.cwd)
            if let conflict = self?.externalModificationError(for: url, displayPath: p, agent: ctx.agentName) {
                return conflict
            }
            let track = (self?.settings.checkpointsEnabled == true)
            let before = track ? self?.checkpoints.captureFile(url) : nil
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
            self?.recordFileObserved(url, agent: ctx.agentName)
            if track {
                _ = self?.checkpoints.recordSingleFileMutation(
                    url: url,
                    before: before,
                    sessionID: ctx.rootSessionID ?? ctx.sessionID,
                    anchorMessageCount: self?.anchorMessageCount(for: ctx),
                    agentName: ctx.agentName,
                    toolName: "write_file"
                )
            }
            return "Wrote \(content.utf8.count) bytes to \(p)"
        }

        r.register("edit_file", "Replace exact text in a file. old_text must match uniquely unless replace_all=true. Pass old_text + new_text for a single replacement, or edits=[{old_text, new_text, replace_all?}, ...] to apply multiple replacements in one file atomically.",
                   schema: Schema.object([
                       "path": Schema.string(),
                       "old_text": Schema.string("Exact text to replace (single-edit mode; must be unique unless replace_all=true)"),
                       "new_text": Schema.string("Replacement text (single-edit mode)"),
                       "replace_all": Schema.boolean("Replace every occurrence of old_text instead of requiring a unique match (default false)"),
                       "edits": Schema.array(of: Schema.object([
                           "old_text": Schema.string(),
                           "new_text": Schema.string(),
                           "replace_all": Schema.boolean("Replace every occurrence of this old_text (default false)"),
                       ], required: ["old_text", "new_text"]), "Multiple sequential replacements in the same file"),
                   ], required: ["path"]),
                   mutating: true) { [weak self] input, ctx in
            guard let p = input["path"]?.stringValue, !p.isEmpty else {
                return "Error: path is required"
            }
            let defaultReplaceAll = input["replace_all"]?.boolValue ?? false
            var rawEdits = input["edits"]
            if case .string(let s) = rawEdits { rawEdits = JSONValue.parse(s) }
            var pairs: [(old: String, new: String, replaceAll: Bool)] = []
            var batchMode = false
            if let list = rawEdits?.arrayValue, !list.isEmpty {
                batchMode = true
                for (i, item) in list.enumerated() {
                    guard let old = item["old_text"]?.stringValue, let new = item["new_text"]?.stringValue else {
                        return "Error: edits[\(i)] requires old_text and new_text"
                    }
                    if old.isEmpty { return "Error: edits[\(i)] old_text must not be empty" }
                    let repAll = item["replace_all"]?.boolValue ?? defaultReplaceAll
                    pairs.append((old, new, repAll))
                }
            } else if let old = input["old_text"]?.stringValue, let new = input["new_text"]?.stringValue {
                if old.isEmpty { return "Error: old_text must not be empty" }
                pairs.append((old, new, defaultReplaceAll))
            } else {
                return "Error: path, old_text and new_text (or non-empty edits) are required"
            }
            let url = PathTools.resolve(p, cwd: ctx.cwd)
            if let conflict = self?.externalModificationError(for: url, displayPath: p, agent: ctx.agentName) {
                return conflict
            }
            guard var text = try? String(contentsOf: url, encoding: .utf8) else { return "Error: cannot read \(p)" }
            for (i, pair) in pairs.enumerated() {
                let ranges = Self.nonOverlappingRanges(of: pair.old, in: text)
                if ranges.isEmpty {
                    return batchMode
                        ? "Error: edits[\(i)] text not found in \(p) (no changes written)"
                        : "Error: text not found in \(p)"
                }
                if ranges.count > 1 && !pair.replaceAll {
                    return batchMode
                        ? "Error: edits[\(i)] old_text matches \(ranges.count) locations in \(p) (no changes written). Include more surrounding context to make old_text unique, or set replace_all=true."
                        : "Error: old_text matches \(ranges.count) locations in \(p). Include more surrounding context to make old_text unique, or set replace_all=true."
                }
                for range in ranges.reversed() {
                    text.replaceSubrange(range, with: pair.new)
                }
            }
            let track = (self?.settings.checkpointsEnabled == true)
            let before = track ? self?.checkpoints.captureFile(url) : nil
            try text.write(to: url, atomically: true, encoding: .utf8)
            self?.recordFileObserved(url, agent: ctx.agentName)
            if track {
                _ = self?.checkpoints.recordSingleFileMutation(
                    url: url,
                    before: before,
                    sessionID: ctx.rootSessionID ?? ctx.sessionID,
                    anchorMessageCount: self?.anchorMessageCount(for: ctx),
                    agentName: ctx.agentName,
                    toolName: "edit_file"
                )
            }
            return pairs.count == 1 ? "Edited \(p)" : "Edited \(p) (\(pairs.count) edits)"
        }

        r.register("glob", "Find files matching a glob pattern; ** matches recursively.",
                   schema: Schema.object(["pattern": Schema.string()], required: ["pattern"])) { input, ctx in
            guard let pattern = input["pattern"]?.stringValue else { return "Error: pattern is required" }
            let matches = PathTools.glob(pattern, root: ctx.cwd)
            if matches.isEmpty { return "(no matches)" }
            var shown = Array(matches.prefix(200))
            if matches.count > 200 { shown.append("... (more matches omitted; narrow the pattern)") }
            return shown.joined(separator: "\n")
        }

        r.register("grep", "Search file contents by regex or literal text (skips binaries, .git, .build, node_modules). Prefer this over bash grep/rg.",
                   schema: Schema.object([
                       "pattern": Schema.string("Regular expression or literal search text"),
                       "path": Schema.string("Optional file or directory path (defaults to working directory)"),
                       "include": Schema.string("Optional file glob filter, e.g. '*.swift' or 'Sources/**/*.swift'"),
                       "case_insensitive": Schema.boolean("Case-insensitive search, default false"),
                       "literal": Schema.boolean("Match pattern as literal text instead of regex, default false"),
                       "context": Schema.integer("Surrounding context lines (0-5), default 0"),
                       "limit": Schema.integer("Max matches to return (1-500), default 100"),
                   ], required: ["pattern"])) { input, ctx in
            guard let pattern = input["pattern"]?.stringValue, !pattern.isEmpty else { return "Error: pattern is required" }
            let rawPath = input["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let target = (rawPath?.isEmpty == false) ? PathTools.resolve(rawPath!, cwd: ctx.cwd) : ctx.cwd
            return PathTools.grep(.init(
                pattern: pattern,
                target: target,
                root: ctx.cwd,
                include: input["include"]?.stringValue,
                caseInsensitive: input["case_insensitive"]?.boolValue ?? false,
                literal: input["literal"]?.boolValue ?? false,
                contextLines: input["context"]?.intValue ?? 0,
                limit: input["limit"]?.intValue ?? 100
            ))
        }

        r.register("web_fetch", "Fetch an HTTP/HTTPS URL (documentation, API JSON, or web page) and return readable text without requiring any API key.",
                   schema: Schema.object([
                       "url": Schema.string("HTTP or HTTPS URL to fetch"),
                       "max_chars": Schema.integer("Maximum characters to return (500-100000, default 25000)"),
                       "raw": Schema.boolean("Return raw body instead of converting HTML to readable text, default false"),
                   ], required: ["url"])) { input, _ in
            guard let url = input["url"]?.stringValue, !url.isEmpty else { return "Error: url is required" }
            let maxChars = input["max_chars"]?.intValue ?? 25_000
            let raw = input["raw"]?.boolValue ?? false
            return await WebFetcher.fetch(urlString: url, maxChars: maxChars, raw: raw)
        }

        // s05 planning
        let todoItem = Schema.object(["content": Schema.string(), "status": Schema.enumString(["pending", "in_progress", "completed"])], required: ["content", "status"])
        r.register("todo_write", "Replace the session todo list. Always batch todo_write in the same turn alongside your other tool calls rather than calling it alone; keep at most one item in_progress while working.",
                   schema: Schema.object(["todos": Schema.array(of: todoItem)], required: ["todos"]), category: .planning) { [weak self] input, ctx in
            guard let runner = self?.runner(for: ctx) else { return "Error: no session" }
            return try runner.todo.update(input["todos"] ?? .array([]))
        }

        // s06 subagents
        r.register("task", """
            Run a subagent with a fresh context and return its final summary (plus agent_id). \
            mode=readonly for research/review (no file edits, read-only bash); mode=write (default) can edit files. \
            model=light uses the cheaper lightweight model. worktree="auto" (or a name) isolates a writer in a git worktree under .worktrees/. \
            run_in_background=true returns immediately; the result arrives later in <background-results>. \
            agent=<profile> uses a saved profile from agents/*.md; agent="acp:<name>" delegates to an external ACP agent. \
            agent_id continues an earlier subagent with its context. Several readonly / background / worktree task calls in one turn run in parallel.
            """,
                   schema: Schema.object([
                    "prompt": Schema.string("Full, self-contained instructions for the subagent"),
                    "description": Schema.string("Short title (3-8 words) shown on the task card"),
                    "mode": Schema.string("readonly | write (default write)"),
                    "model": Schema.string("main (default) | light"),
                    "agent": Schema.string("Profile name from agents/*.md, or acp:<name> for an external agent"),
                    "agent_id": Schema.string("Continue an existing subagent (from a previous task result)"),
                    "run_in_background": Schema.boolean("Return immediately and deliver the result later"),
                    "max_turns": Schema.integer("Turn limit (default from settings, max 200)"),
                    "timeout_seconds": Schema.integer("Wall-clock limit in seconds (30-7200)"),
                    "token_budget": Schema.integer("Optional token budget; the subagent stops with a handoff summary when reached"),
                    "worktree": Schema.string("auto or a worktree name: run in an isolated git worktree"),
                    "session_id": Schema.string("For acp:<name>: continue that external agent session"),
                   ], required: ["prompt"]),
                   category: .agents) { [weak self] input, ctx in
            guard let self else { return "Error: harness gone" }
            return try await self.runSubagent(SubagentRequest(input: input), parent: ctx)
        }

        r.register("subagent_status", "List this session's subagents (or one by agent_id): status, progress, recent steps and result preview.",
                   schema: Schema.object(["agent_id": Schema.string("Optional agent_id")]),
                   category: .agents) { [weak self] input, ctx in
            guard let self else { return "Error: harness gone" }
            return self.describeSubagents(input["agent_id"]?.stringValue, parent: ctx)
        }

        r.register("cancel_subagent", "Cancel a running subagent or external-agent delegation by agent_id.",
                   schema: Schema.object(["agent_id": Schema.string()], required: ["agent_id"]),
                   category: .agents) { [weak self] input, ctx in
            guard let self else { return "Error: harness gone" }
            guard let id = input["agent_id"]?.stringValue else { return "Error: agent_id is required" }
            return self.cancelSubagent(id, parent: ctx)
        }

        r.register("delegate_agent", "Delegate a task to an external coding agent over the Agent Client Protocol (ACP), e.g. Gemini CLI, Claude Code or Codex. Pass session_id from an earlier result to continue the same external session.",
                   schema: Schema.object([
                    "agent": Schema.string("Configured ACP agent name"),
                    "prompt": Schema.string("Full instructions"),
                    "session_id": Schema.string("Continue an existing external session"),
                    "mode": Schema.string("Optional session mode id (e.g. the agent's plan / default mode)"),
                    "description": Schema.string("Short title for the card"),
                    "worktree": Schema.string("auto or a name: run in an isolated git worktree"),
                    "run_in_background": Schema.boolean("Return immediately and deliver the result later"),
                   ], required: ["agent", "prompt"]),
                   category: .agents, mutating: true) { [weak self] input, ctx in
            guard let self else { return "Error: harness gone" }
            guard let agent = input["agent"]?.stringValue, let prompt = input["prompt"]?.stringValue else { return "Error: agent and prompt are required" }
            var req = ACPDelegateRequest(agent: agent, prompt: prompt)
            req.sessionID = input["session_id"]?.stringValue
            req.mode = input["mode"]?.stringValue
            req.title = input["description"]?.stringValue
            req.worktree = input["worktree"]?.stringValue
            req.background = input["run_in_background"]?.boolValue ?? false
            return try await self.acp.delegate(req, parent: ctx)
        }

        // s07 skills
        r.register("load_skill", "Load the full instructions of a skill by name.",
                   schema: Schema.object(["name": Schema.string()], required: ["name"]), category: .skills) { [weak self] input, _ in
            guard let self else { return "Error" }
            self.skills.scan()
            return self.skills.load(input["name"]?.stringValue ?? "")
        }

        // s08 compaction
        r.register("compact", "Summarize the conversation so far to free context. Use when the history is long.",
                   schema: Schema.object([:]), category: .core) { [weak self] _, ctx in
            guard let runner = self?.runner(for: ctx) else { return "Error: no session" }
            runner.compactRequested = true
            return "Compaction scheduled after this tool batch."
        }

        // s09 memory (explicit save; selection/extraction are automatic)
        r.register("save_memory", "Save a durable memory for future sessions (user preference, feedback, project fact, or reference).",
                   schema: Schema.object(["name": Schema.string(), "type": Schema.enumString(MemoryStore.types), "description": Schema.string("One line"),
                                          "body": Schema.string()], required: ["name", "type", "description", "body"]),
                   category: .memory, mutating: true) { [weak self] input, _ in
            guard let self else { return "Error" }
            let url = try self.memory.write(name: input["name"]?.stringValue ?? "", type: input["type"]?.stringValue ?? "",
                                            description: input["description"]?.stringValue ?? "", body: input["body"]?.stringValue ?? "")
            return "Saved memory \(url.lastPathComponent)"
        }

        // s10 task graph
        r.register("create_task", "Create a task and return its runtime-generated ID.",
                   schema: Schema.object(["subject": Schema.string(), "description": Schema.string()], required: ["subject"]),
                   category: .tasks, mutating: true) { [weak self] input, _ in
            guard let self else { return "Error" }
            let t = try self.tasks.create(subject: input["subject"]?.stringValue ?? "", description: input["description"]?.stringValue ?? "")
            return "Created \(t.id) (\(t.subject))"
        }
        r.register("update_task", "Add dependencies using IDs returned by create_task.",
                   schema: Schema.object(["task_id": Schema.string(), "addBlockedBy": Schema.array(of: Schema.string())], required: ["task_id", "addBlockedBy"]),
                   category: .tasks, mutating: true) { [weak self] input, _ in
            guard let self else { return "Error" }
            let deps = (input["addBlockedBy"]?.arrayValue ?? []).compactMap { $0.stringValue }
            return self.tasks.render(try self.tasks.addDependencies(input["task_id"]?.stringValue ?? "", deps))
        }
        r.register("list_tasks", "List tasks with status, owner, and dependencies.", schema: Schema.object([:]), category: .tasks) { [weak self] _, _ in
            self?.tasks.renderAll() ?? ""
        }
        r.register("get_task", "Get a task by ID.", schema: Schema.object(["task_id": Schema.string()], required: ["task_id"]), category: .tasks) { [weak self] input, _ in
            try self?.tasks.detail(input["task_id"]?.stringValue ?? "") ?? ""
        }
        r.register("claim_task", "Claim a pending task whose dependencies are complete.",
                   schema: Schema.object(["task_id": Schema.string()], required: ["task_id"]), category: .tasks, mutating: true) { [weak self] input, ctx in
            guard let self else { return "Error" }
            return try self.tasks.claim(input["task_id"]?.stringValue ?? "", owner: self.rootAgent(ctx.agentName))
        }
        r.register("complete_task", "Complete the task claimed by this agent.",
                   schema: Schema.object(["task_id": Schema.string()], required: ["task_id"]), category: .tasks, mutating: true) { [weak self] input, ctx in
            guard let self else { return "Error" }
            return try self.tasks.complete(input["task_id"]?.stringValue ?? "", owner: self.rootAgent(ctx.agentName))
        }

        // s11 background
        r.register("check_background", "Inspect background jobs or a job's partial output by id. Do not poll in a loop; finished jobs are delivered automatically in <background-results>.",
                   schema: Schema.object(["id": Schema.string()]), category: .background) { [weak self] input, _ in
            self?.background.describe(input["id"]?.stringValue) ?? ""
        }

        // s12 cron
        r.register("schedule_cron", "Schedule a prompt with a 5-field cron expression (minute hour day month weekday, local time). Default mode='isolated' runs each trigger in a clean headless context; mode='session' posts into the current session.",
                   schema: Schema.object(["cron": Schema.string(), "prompt": Schema.string(), "recurring": Schema.boolean("Default true"),
                                          "durable": Schema.boolean("Persist across restarts, default true"),
                                          "mode": Schema.enumString(["isolated", "session"], "isolated (default, fresh context per run) or session (bound to this session)")], required: ["cron", "prompt"]),
                   category: .schedule, mutating: true) { [weak self] input, ctx in
            guard let self else { return "Error" }
            let rawMode = input["mode"]?.stringValue ?? CronMode.isolated.rawValue
            guard let mode = CronMode(rawValue: rawMode) else { return "Error: mode must be 'isolated' or 'session'" }
            let sid = mode == .session ? (ctx.rootSessionID ?? ctx.sessionID) : nil
            let j = try self.cron.schedule(cron: input["cron"]?.stringValue ?? "", prompt: input["prompt"]?.stringValue ?? "",
                                           recurring: input["recurring"]?.boolValue ?? true, durable: input["durable"]?.boolValue ?? true,
                                           mode: mode, sessionID: sid)
            return "Scheduled \(j.id) (\(j.mode.rawValue)): [\(j.cron)] \(j.prompt.prefix(60))"
        }
        r.register("list_crons", "List scheduled cron jobs.", schema: Schema.object([:]), category: .schedule) { [weak self] _, _ in
            self?.cron.render() ?? ""
        }
        r.register("cancel_cron", "Cancel a cron job by ID.", schema: Schema.object(["id": Schema.string()], required: ["id"]),
                   category: .schedule, mutating: true) { [weak self] input, _ in
            self?.cancelCron(input["id"]?.stringValue ?? "") ?? ""
        }

        // s13 teams
        r.register("spawn_teammate", "Create a persistent teammate that works through ready tasks and reports back.",
                   schema: Schema.object(["name": Schema.string(), "role": Schema.string(), "prompt": Schema.string("First instructions"),
                                          "require_plan": Schema.boolean("Teammate must submit a plan and get approval before changing files or running commands")], required: ["name", "role", "prompt"]),
                   category: .team, mutating: true) { [weak self] input, ctx in
            guard let self else { return "Error" }
            if let sid = ctx.rootSessionID { self.team.leadSessionID = sid }
            return self.team.spawn(name: input["name"]?.stringValue ?? "", role: input["role"]?.stringValue ?? "", prompt: input["prompt"]?.stringValue ?? "",
                                   requirePlan: input["require_plan"]?.boolValue ?? false)
        }
        r.register("request_plan", "Ask a teammate to submit a plan for a task and wait for your approval before changing anything.",
                   schema: Schema.object(["teammate": Schema.string(), "task": Schema.string("What to plan")], required: ["teammate", "task"]),
                   category: .team, mutating: true) { [weak self] input, ctx in
            if let sid = ctx.rootSessionID { self?.team.leadSessionID = sid }
            return self?.team.requestPlan(teammate: input["teammate"]?.stringValue ?? "", task: input["task"]?.stringValue ?? "") ?? ""
        }
        r.register("review_plan", "Approve or reject a plan submitted by a teammate (see request_id in <team-events>).",
                   schema: Schema.object(["request_id": Schema.string(), "approve": Schema.boolean(), "feedback": Schema.string("Optional note for the teammate")], required: ["request_id", "approve"]),
                   category: .team, mutating: true) { [weak self] input, ctx in
            if let sid = ctx.rootSessionID { self?.team.leadSessionID = sid }
            return self?.team.reviewPlan(id: input["request_id"]?.stringValue ?? "", approve: input["approve"]?.boolValue ?? false, feedback: input["feedback"]?.stringValue ?? "") ?? ""
        }
        r.register("submit_plan", "Teammates only: submit your plan to the lead for approval, then stop and wait.",
                   schema: Schema.object(["plan": Schema.string("The plan: steps, files you will touch, risks")], required: ["plan"]),
                   category: .team) { [weak self] input, ctx in
            self?.team.submitPlan(from: ctx.agentName, plan: input["plan"]?.stringValue ?? "") ?? ""
        }
        r.register("list_teammates", "List teammates and their status.", schema: Schema.object([:]), category: .team) { [weak self] _, _ in
            self?.team.render() ?? ""
        }
        r.register("send_message", "Send a message to a teammate (or to 'lead').",
                   schema: Schema.object(["to": Schema.string(), "content": Schema.string()], required: ["to", "content"]), category: .team) { [weak self] input, ctx in
            guard let self else { return "Error" }
            let to = input["to"]?.stringValue ?? ""
            guard to == "lead" || self.team.teammates[to] != nil else { return "Error: unknown recipient \(to)" }
            self.team.bus.send(from: self.rootAgent(ctx.agentName), to: to, content: input["content"]?.stringValue ?? "")
            return "Sent to \(to)"
        }
        r.register("request_shutdown", "Ask a teammate to stop.", schema: Schema.object(["teammate": Schema.string()], required: ["teammate"]),
                   category: .team, mutating: true) { [weak self] input, _ in
            self?.team.requestShutdown(input["teammate"]?.stringValue ?? "") ?? ""
        }
        r.register("create_worktree", "Create an isolated working directory (git worktree when possible) bound to a pending task.",
                   schema: Schema.object(["name": Schema.string(), "task_id": Schema.string()], required: ["name", "task_id"]),
                   category: .team, mutating: true) { [weak self] input, _ in
            guard let self else { return "Error" }
            return await self.team.createWorktree(name: input["name"]?.stringValue ?? "", taskID: input["task_id"]?.stringValue ?? "")
        }
        r.register("remove_worktree", "Remove a task worktree.",
                   schema: Schema.object(["name": Schema.string(), "discard_changes": Schema.boolean()], required: ["name"]),
                   category: .team, mutating: true) { [weak self] input, _ in
            guard let self else { return "Error" }
            return await self.team.removeWorktree(name: input["name"]?.stringValue ?? "", discard: input["discard_changes"]?.boolValue ?? false)
        }

        // s14 MCP
        r.register("connect_mcp", "Connect a configured MCP server; its tools join the tool pool as mcp__<server>__<tool>.",
                   schema: Schema.object(["name": Schema.string()], required: ["name"]), category: .mcp, mutating: true) { [weak self] input, _ in
            guard let self else { return "Error" }
            return await self.mcp.connect(input["name"]?.stringValue ?? "")
        }

        // s16 workflows
        r.register("Workflow", "Run a saved workflow (workflows/*.json) by name. args must be a JSON object holding the parameters listed for that workflow in the system prompt; a missing required one fails with an error that names it. Each step is a tool-free model call that cannot read files, so put any content it needs (e.g. the diff text) in args. To resume a failed run pass resume_from_run_id (omit args to reuse the original ones). It does not modify project files; it only writes run logs under .runtime/.",
                   schema: Schema.object(["name": Schema.string(), "args": Schema.object([:]), "resume_from_run_id": Schema.string()], required: ["name"]),
                   category: .workflow, mutating: false) { [weak self] input, _ in
            guard let self else { return "Error" }
            return try await self.workflows.run(name: input["name"]?.stringValue ?? "", args: input["args"] ?? .object([:]),
                                                resumeFrom: input["resume_from_run_id"]?.stringValue)
        }
    }

    /// Runner lookup for session-scoped tools (todo, compact).
    func runner(for ctx: ToolContext) -> AgentRunner? {
        guard let id = ctx.sessionID else { return nil }
        return runners.first { $0.value?.id == id }?.value
    }

    nonisolated static func nonOverlappingRanges(of needle: String, in haystack: String) -> [Range<String.Index>] {
        guard !needle.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let r = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            ranges.append(r)
            searchStart = r.upperBound
        }
        return ranges
    }
}
