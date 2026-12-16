import Foundation
import Darwin

// MARK: - Configuration

/// An external coding agent spoken to over the Agent Client Protocol (https://agentclientprotocol.com).
struct ACPAgentConfig: Codable, Identifiable, Equatable, Hashable {
    var id = UUID()
    var name: String
    var command: String
    var args: [String] = []
    var env: [String: String] = [:]
    /// Session mode applied after session/new (empty = agent default).
    var defaultMode: String = ""
    /// Auth method id to call "authenticate" with when the agent says authentication is required.
    var authMethodID: String = ""
    /// Forward the workspace's configured MCP servers to the agent in session/new.
    var passMCPServers = true
    var enabled = true

    init(name: String, command: String, args: [String] = [], env: [String: String] = [:]) {
        self.name = name
        self.command = command
        self.args = args
        self.env = env
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "agent"
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        args = try c.decodeIfPresent([String].self, forKey: .args) ?? []
        env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        defaultMode = try c.decodeIfPresent(String.self, forKey: .defaultMode) ?? ""
        authMethodID = try c.decodeIfPresent(String.self, forKey: .authMethodID) ?? ""
        passMCPServers = try c.decodeIfPresent(Bool.self, forKey: .passMCPServers) ?? true
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    static func isValidName(_ n: String) -> Bool { SubagentProfile.isValidName(n) }

    /// Same launch semantics as MCP servers: command is passed to a login zsh verbatim, args are quoted.
    var shellCommand: String { ([command] + args.map(MCPStdioClient.shellQuote)).joined(separator: " ") }
}

struct ACPDelegateRequest {
    var agent: String
    var prompt: String
    var sessionID: String? = nil
    var mode: String? = nil
    var title: String? = nil
    var worktree: String? = nil
    var background = false
}

struct ACPAuditRecord: Identifiable, Equatable {
    let id = UUID()
    var agent: String
    var sessionID: String
    var startedAt: Date
    var duration: TimeInterval
    var toolCalls: Int
    var filesChanged: [String]
    var stopReason: String
    var error: String?
}

enum ACPError: Error, LocalizedError, Equatable {
    case launch(String)
    case notRunning
    case exited(String)
    case timeout(String)
    case rpc(code: Int, message: String)
    case protocolError(String)

    var errorDescription: String? {
        switch self {
        case .launch(let m): return "无法启动外部智能体：\(m)"
        case .notRunning: return "外部智能体进程未运行"
        case .exited(let m): return "外部智能体进程已退出\(m.isEmpty ? "" : "：\(m)")"
        case .timeout(let m): return "等待外部智能体响应超时（\(m)）"
        case .rpc(let code, let message): return "外部智能体返回错误 \(code)：\(message)"
        case .protocolError(let m): return "ACP 协议错误：\(m)"
        }
    }
}

// MARK: - Transport

/// Bidirectional newline-delimited JSON-RPC 2.0 over a child process's stdio.
/// All messages are handled on the main actor in arrival order, so session/update notifications are
/// always processed before the response that follows them.
@MainActor
final class ACPConnection {
    enum Event: Sendable { case message(JSONValue), exit(Int32) }

    final class LineBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ d: Data) -> [Data] {
            lock.lock(); defer { lock.unlock() }
            data.append(d)
            var lines: [Data] = []
            while let nl = data.firstIndex(of: 0x0A) {
                let line = data[data.startIndex..<nl]
                data = Data(data[(nl + 1)...])
                if !line.isEmpty { lines.append(Data(line)) }
            }
            return lines
        }
    }

    final class TextTail: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        func append(_ s: String) {
            lock.lock(); defer { lock.unlock() }
            text += s
            if text.count > 8000 { text = String(text.suffix(6000)) }
        }
        var value: String { lock.lock(); defer { lock.unlock() }; return text }
    }

    let label: String
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let stderrTail = TextTail()
    private var pending: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private var nextID = 1
    private var pump: Task<Void, Never>?
    private(set) var isRunning = false
    private(set) var exitStatus: Int32?
    var onRequest: ((String, JSONValue) async throws -> JSONValue)?
    var onNotification: ((String, JSONValue) -> Void)?
    var onExit: ((Int32) -> Void)?

    init(label: String) { self.label = label }

    var stderrText: String { stderrTail.value }
    var pid: pid_t { process.processIdentifier }

    func start(shellCommand: String, env: [String: String], cwd: URL) throws {
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "exec " + shellCommand]
        var e = ShellRunner.environment
        for (k, v) in env { e[k] = v }
        process.environment = e
        process.currentDirectoryURL = cwd
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let (stream, cont) = AsyncStream<Event>.makeStream()
        let buffer = LineBuffer()
        stdoutPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            for line in buffer.append(d) {
                if let v = JSONValue.parse(data: line) { cont.yield(.message(v)) }
            }
        }
        let tail = stderrTail
        stderrPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            tail.append(String(decoding: d, as: UTF8.self))
        }
        process.terminationHandler = { p in
            cont.yield(.exit(p.terminationStatus))
            cont.finish()
        }
        do { try process.run() } catch { throw ACPError.launch(error.localizedDescription) }
        isRunning = true
        _ = setpgid(process.processIdentifier, process.processIdentifier)
        pump = Task { @MainActor [weak self] in
            for await ev in stream { self?.dispatch(ev) }
        }
    }

    static func idKey(_ v: JSONValue?) -> String? {
        guard let v else { return nil }
        switch v {
        case .number(let n): return n == n.rounded() ? "n:\(Int64(n))" : "n:\(n)"
        case .string(let s): return "s:\(s)"
        default: return nil
        }
    }

    private func dispatch(_ ev: Event) {
        switch ev {
        case .exit(let status):
            isRunning = false
            exitStatus = status
            let tail = String(stderrText.suffix(600)).trimmingCharacters(in: .whitespacesAndNewlines)
            let failing = pending
            pending.removeAll()
            for (_, c) in failing { c.resume(throwing: ACPError.exited("退出码 \(status)\(tail.isEmpty ? "" : "；stderr：\(tail)")")) }
            onExit?(status)
        case .message(let msg):
            if let method = msg["method"]?.stringValue {
                let params = msg["params"] ?? .null
                if let id = msg["id"], ACPConnection.idKey(id) != nil {
                    Task { @MainActor [weak self] in await self?.answer(id: id, method: method, params: params) }
                } else {
                    onNotification?(method, params)
                }
                return
            }
            guard let key = ACPConnection.idKey(msg["id"]), let c = pending.removeValue(forKey: key) else { return }
            if let err = msg["error"], !err.isNull {
                c.resume(throwing: ACPError.rpc(code: err["code"]?.intValue ?? -32603, message: err["message"]?.stringValue ?? "error"))
            } else {
                c.resume(returning: msg["result"] ?? .null)
            }
        }
    }

    private func answer(id: JSONValue, method: String, params: JSONValue) async {
        do {
            guard let handler = onRequest else { throw ACPError.rpc(code: -32601, message: "Method not found: \(method)") }
            let result = try await handler(method, params)
            try? send(["jsonrpc": "2.0", "id": id, "result": result])
        } catch ACPError.rpc(let code, let message) {
            try? send(["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(message)]])
        } catch {
            try? send(["jsonrpc": "2.0", "id": id, "error": ["code": -32603, "message": .string(error.localizedDescription)]])
        }
    }

    func send(_ msg: JSONValue) throws {
        guard isRunning else { throw ACPError.notRunning }
        var data = Data(msg.jsonString().utf8)
        data.append(0x0A)
        try stdinPipe.fileHandleForWriting.write(contentsOf: data)
    }

    func notify(_ method: String, _ params: JSONValue) {
        try? send(["jsonrpc": "2.0", "method": .string(method), "params": params])
    }

    /// Sends a request; timeout <= 0 waits until the response or process exit.
    func request(_ method: String, _ params: JSONValue, timeout: TimeInterval = 60) async throws -> JSONValue {
        guard isRunning else { throw ACPError.notRunning }
        let id = nextID
        nextID += 1
        let key = "n:\(id)"
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSONValue, Error>) in
            pending[key] = c
            do {
                try send(["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params])
            } catch {
                pending[key] = nil
                c.resume(throwing: error)
                return
            }
            if timeout > 0 {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    if let c = self?.pending.removeValue(forKey: key) { c.resume(throwing: ACPError.timeout(method)) }
                }
            }
        }
    }

    /// Close stdin, SIGTERM the process group, SIGKILL after a grace period.
    func stop(grace: TimeInterval = 2) {
        guard isRunning else { return }
        try? stdinPipe.fileHandleForWriting.close()
        let pid = process.processIdentifier
        let process = self.process
        if pid > 1 { _ = Darwin.kill(-pid, SIGTERM); _ = Darwin.kill(pid, SIGTERM) }
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            if process.isRunning, pid > 1 {
                _ = Darwin.kill(-pid, SIGKILL)
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }
}

// MARK: - Per-agent client

@MainActor
final class ACPSessionState {
    let id: String
    var cwd: URL
    var rootSessionID: UUID?
    var parent: ToolContext?
    weak var handle: SubagentHandle?
    var interactive = true
    var cancelled = false
    var text = ""
    var thoughts = ""
    var toolCalls: [String: String] = [:]   // toolCallId -> title
    var toolCallCount = 0
    var filesChanged: [String] = []
    var currentMode: String?
    var approvalTasks: [Task<ApprovalAnswer, Never>] = []
    var prompting = false

    init(id: String, cwd: URL) {
        self.id = id
        self.cwd = cwd
    }

    func resetTurn() {
        cancelled = false
        text = ""
        thoughts = ""
        toolCallCount = 0
        filesChanged = []
    }
}

@MainActor
final class ACPTerminal {
    let id: String
    let command: String
    let outputByteLimit: Int
    var task: Task<ShellResult, Never>?
    var result: ShellResult?

    init(id: String, command: String, outputByteLimit: Int) {
        self.id = id
        self.command = command
        self.outputByteLimit = outputByteLimit
    }

    /// Output truncated from the beginning to the byte limit, at a character boundary.
    func output() -> (String, Bool) {
        let text = result?.output ?? ""
        let data = Data(text.utf8)
        guard outputByteLimit > 0, data.count > outputByteLimit else { return (text, false) }
        var start = data.count - outputByteLimit
        while start < data.count, (data[start] & 0xC0) == 0x80 { start += 1 }
        return (String(decoding: data[start...], as: UTF8.self), true)
    }
}

@MainActor
final class ACPAgentClient {
    let config: ACPAgentConfig
    let connection: ACPConnection
    private(set) var agentInfo = ""
    private(set) var protocolVersion = 0
    private(set) var supportsLoadSession = false
    private(set) var authMethods: [(id: String, name: String)] = []
    var sessions: [String: ACPSessionState] = [:]
    var terminals: [String: ACPTerminal] = [:]
    var lastUsed = Date()

    init(config: ACPAgentConfig) {
        self.config = config
        self.connection = ACPConnection(label: config.name)
    }

    var isRunning: Bool { connection.isRunning }

    static var clientVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    func start(cwd: URL) async throws {
        try connection.start(shellCommand: config.shellCommand, env: config.env, cwd: cwd)
        let r = try await connection.request("initialize", [
            "protocolVersion": 1,
            "clientCapabilities": ["fs": ["readTextFile": true, "writeTextFile": true], "terminal": true],
            "clientInfo": ["name": "HarnessStudio", "title": "HarnessStudio", "version": .string(Self.clientVersion)],
        ], timeout: 45)
        protocolVersion = r["protocolVersion"]?.intValue ?? 0
        guard protocolVersion == 1 else {
            connection.stop()
            throw ACPError.protocolError("不支持的协议版本 \(protocolVersion)（HarnessStudio 支持 v1）")
        }
        supportsLoadSession = r["agentCapabilities"]?["loadSession"]?.boolValue ?? false
        authMethods = (r["authMethods"]?.arrayValue ?? []).compactMap { m in
            guard let id = m["id"]?.stringValue else { return nil }
            return (id, m["name"]?.stringValue ?? id)
        }
        if let info = r["agentInfo"] {
            agentInfo = [info["title"]?.stringValue ?? info["name"]?.stringValue, info["version"]?.stringValue].compactMap { $0 }.joined(separator: " ")
        }
    }

    private static func isAuthError(_ error: Error) -> Bool {
        if case ACPError.rpc(let code, let message) = error {
            return code == -32000 || message.lowercased().contains("auth")
        }
        return false
    }

    private func withAuth(_ op: () async throws -> JSONValue) async throws -> JSONValue {
        do { return try await op() } catch where Self.isAuthError(error) {
            let method = config.authMethodID.trimmingCharacters(in: .whitespaces)
            guard !method.isEmpty else {
                let list = authMethods.map { "\($0.name)（\($0.id)）" }.joined(separator: "、")
                throw ACPError.protocolError("外部智能体需要登录。\(list.isEmpty ? "" : "可用认证方式：\(list)。")请先在终端里运行该 CLI 完成登录，或在设置中填写认证方式 ID 后重试。")
            }
            _ = try await connection.request("authenticate", ["methodId": .string(method)], timeout: 300)
            return try await op()
        }
    }

    func newSession(cwd: URL, mcpServers: JSONValue) async throws -> ACPSessionState {
        let r = try await withAuth {
            try await self.connection.request("session/new", ["cwd": .string(cwd.path), "mcpServers": mcpServers], timeout: 120)
        }
        guard let sid = r["sessionId"]?.stringValue else { throw ACPError.protocolError("session/new 未返回 sessionId") }
        let s = ACPSessionState(id: sid, cwd: cwd)
        s.currentMode = r["modes"]?["currentModeId"]?.stringValue
        sessions[sid] = s
        return s
    }

    func loadSession(_ sid: String, cwd: URL, mcpServers: JSONValue) async throws -> ACPSessionState {
        guard supportsLoadSession else { throw ACPError.protocolError("该智能体不支持 session/load，无法恢复会话 \(sid)") }
        let s = ACPSessionState(id: sid, cwd: cwd)
        sessions[sid] = s
        do {
            _ = try await withAuth {
                try await self.connection.request("session/load", ["sessionId": .string(sid), "cwd": .string(cwd.path), "mcpServers": mcpServers], timeout: 120)
            }
        } catch {
            sessions[sid] = nil
            throw error
        }
        s.text = ""
        s.thoughts = ""
        return s
    }

    func setMode(_ sid: String, _ mode: String) async throws {
        _ = try await connection.request("session/set_mode", ["sessionId": .string(sid), "modeId": .string(mode)], timeout: 30)
        sessions[sid]?.currentMode = mode
    }

    func setConfigOption(_ sid: String, configID: String, value: JSONValue) async throws -> JSONValue {
        var params: [String: JSONValue] = ["sessionId": .string(sid), "configId": .string(configID), "value": value]
        if case .bool = value { params["type"] = "boolean" }
        return try await connection.request("session/set_config_option", .object(params), timeout: 30)
    }

    func prompt(_ s: ACPSessionState, text: String) async throws -> String {
        s.prompting = true
        defer { s.prompting = false; lastUsed = Date() }
        let r = try await connection.request("session/prompt", [
            "sessionId": .string(s.id),
            "prompt": [["type": "text", "text": .string(text)]],
        ], timeout: 0)
        return r["stopReason"]?.stringValue ?? "end_turn"
    }

    /// session/cancel: answer pending permission prompts with "cancelled" and notify the agent.
    func cancel(_ s: ACPSessionState) {
        s.cancelled = true
        for t in s.approvalTasks { t.cancel() }
        connection.notify("session/cancel", ["sessionId": .string(s.id)])
    }

    func handleUpdate(_ params: JSONValue) {
        guard let sid = params["sessionId"]?.stringValue, let s = sessions[sid] else { return }
        let u = params["update"] ?? .null
        let kind = u["sessionUpdate"]?.stringValue ?? ""
        let h = s.handle
        switch kind {
        case "agent_message_chunk":
            if let t = u["content"]?["text"]?.stringValue {
                s.text += t
                h?.liveText = String(s.text.suffix(600))
            }
        case "agent_thought_chunk":
            if let t = u["content"]?["text"]?.stringValue, s.thoughts.count < 40_000 { s.thoughts += t }
        case "tool_call":
            let id = u["toolCallId"]?.stringValue ?? UUID().uuidString
            let title = u["title"]?.stringValue ?? "工具调用"
            s.toolCalls[id] = title
            s.toolCallCount += 1
            let status = Self.stepStatus(u["status"]?.stringValue)
            h?.addStep(SubagentStep(id: id, title: title, detail: u["kind"]?.stringValue ?? "", status: status))
            h?.transcript.append("🔧 \(title)")
        case "tool_call_update":
            guard let id = u["toolCallId"]?.stringValue else { return }
            if let title = u["title"]?.stringValue { s.toolCalls[id] = title }
            let status = u["status"]?.stringValue
            var output: String? = nil
            if let content = u["content"]?.arrayValue {
                let texts = content.compactMap { $0["content"]?["text"]?.stringValue ?? $0["text"]?.stringValue }
                if !texts.isEmpty { output = texts.joined(separator: "\n") }
            }
            h?.updateStep(id, status: status.map { Self.stepStatus($0) }, title: u["title"]?.stringValue, output: output)
        case "plan":
            let entries = (u["entries"]?.arrayValue ?? []).map { e in
                "[\(e["status"]?.stringValue ?? "pending")] \(e["content"]?.stringValue ?? "")"
            }
            if !entries.isEmpty { h?.transcript.append("📋 计划\n" + entries.joined(separator: "\n")) }
        case "current_mode_update":
            s.currentMode = u["currentModeId"]?.stringValue ?? s.currentMode
        default:
            break
        }
    }

    static func stepStatus(_ s: String?) -> String {
        switch s {
        case "completed": return "done"
        case "failed": return "error"
        default: return "running"
        }
    }

    func shutdown() {
        for t in terminals.values { t.task?.cancel() }
        terminals.removeAll()
        for s in sessions.values where s.prompting { cancel(s) }
        connection.stop()
    }
}

// MARK: - Manager

@MainActor
final class ACPManager {
    unowned let harness: Harness
    private(set) var clients: [String: ACPAgentClient] = [:]
    private(set) var audit: [ACPAuditRecord] = []
    /// How long a permission prompt may wait for the user before it is rejected (headless safety).
    var approvalTimeout: TimeInterval = 600
    var cancelGrace: TimeInterval = 10
    var onChange: (() -> Void)?

    init(harness: Harness) { self.harness = harness }

    var configs: [ACPAgentConfig] { harness.settings.acpAgents.filter(\.enabled) }

    func config(named n: String) -> ACPAgentConfig? {
        configs.first { $0.name.lowercased() == n.lowercased() }
    }

    // MARK: Detection & health

    static let knownAgents: [(name: String, binary: String, args: [String])] = [
        ("gemini", "gemini", ["--experimental-acp"]),
        ("claude-code", "claude-code-acp", []),
        ("codex", "codex-acp", []),
        ("qwen", "qwen", ["--experimental-acp"]),
        ("goose", "goose", ["acp"]),
    ]

    /// Finds known ACP-capable CLIs on the login-shell PATH.
    static func detect() async -> [ACPAgentConfig] {
        var found: [ACPAgentConfig] = []
        let home = FileManager.default.homeDirectoryForCurrentUser
        for a in knownAgents {
            let r = await ShellRunner.run("command -v \(a.binary)", cwd: home, timeout: 20, sandbox: nil)
            let path = r.output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix("/") }
            if r.exitCode == 0, let path {
                found.append(ACPAgentConfig(name: a.name, command: MCPStdioClient.shellQuote(path), args: a.args))
            }
        }
        return found
    }

    /// Launches the agent, runs initialize, and reports what it supports (used by the settings "测试" button).
    static func test(_ config: ACPAgentConfig, cwd: URL) async -> (ok: Bool, message: String) {
        let client = ACPAgentClient(config: config)
        defer { client.shutdown() }
        do {
            try await client.start(cwd: cwd)
            var lines = ["连接成功：\(client.agentInfo.isEmpty ? config.name : client.agentInfo)，ACP 协议 v\(client.protocolVersion)"]
            lines.append("恢复会话（session/load）：\(client.supportsLoadSession ? "支持" : "不支持")")
            if !client.authMethods.isEmpty {
                lines.append("认证方式：" + client.authMethods.map { "\($0.name)（\($0.id)）" }.joined(separator: "、"))
            }
            return (true, lines.joined(separator: "\n"))
        } catch {
            let tail = String(client.connection.stderrText.suffix(800)).trimmingCharacters(in: .whitespacesAndNewlines)
            return (false, error.localizedDescription + (tail.isEmpty ? "" : "\nstderr：\(tail)"))
        }
    }

    // MARK: Pool

    func acquire(_ config: ACPAgentConfig, cwd: URL) async throws -> ACPAgentClient {
        if let c = clients[config.name.lowercased()] {
            if c.isRunning && c.config == config { return c }
            c.shutdown()
            clients[config.name.lowercased()] = nil
        }
        let client = ACPAgentClient(config: config)
        client.connection.onNotification = { [weak client] method, params in
            if method == "session/update" { client?.handleUpdate(params) }
        }
        client.connection.onRequest = { [weak self, weak client] method, params in
            guard let self, let client else { throw ACPError.rpc(code: -32603, message: "client gone") }
            return try await self.handleRequest(client, method: method, params: params)
        }
        let key = config.name.lowercased()
        client.connection.onExit = { [weak self, weak client] status in
            guard let self, let client else { return }
            if self.clients[key] === client { self.clients[key] = nil }
            for t in client.terminals.values { t.task?.cancel() }
            self.harness.log("acp:\(config.name)", "进程退出（\(status)）")
            self.onChange?()
        }
        do {
            try await client.start(cwd: harness.workspace)
        } catch {
            let tail = String(client.connection.stderrText.suffix(600)).trimmingCharacters(in: .whitespacesAndNewlines)
            client.shutdown()
            if tail.isEmpty { throw error }
            throw ACPError.launch("\(error.localizedDescription)\nstderr：\(tail)")
        }
        clients[key] = client
        harness.log("acp:\(config.name)", "已连接 \(client.agentInfo)")
        onChange?()
        return client
    }

    func shutdown() {
        for c in clients.values { c.shutdown() }
        clients.removeAll()
    }

    func mcpServersJSON(for config: ACPAgentConfig) -> JSONValue {
        guard config.passMCPServers else { return .array([]) }
        return .array(harness.mcp.configs.map { s in
            .object([
                "name": .string(s.name),
                "command": .string(s.command),
                "args": .array(s.args.map { .string($0) }),
                "env": .array(s.env.sorted { $0.key < $1.key }.map { .object(["name": .string($0.key), "value": .string($0.value)]) }),
            ])
        })
    }

    // MARK: Delegation

    func delegate(_ req: ACPDelegateRequest, parent: ToolContext) async throws -> String {
        let prompt = req.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return "Error: prompt is required" }
        if parent.depth > 0 { return "Error: subagents cannot delegate to external agents" }
        guard let cfg = config(named: req.agent) else {
            let names = configs.map(\.name)
            return "Error: unknown ACP agent '\(req.agent)'. Configured: \(names.isEmpty ? "(none — add one in 设置 → 外部智能体)" : names.joined(separator: ", "))"
        }
        let rootSession = parent.rootSessionID ?? parent.sessionID
        var cwd = parent.cwd
        var worktreeURL: URL? = nil
        if let wt = req.worktree?.trimmingCharacters(in: .whitespaces), !wt.isEmpty, !["false", "no", "none"].contains(wt.lowercased()) {
            let name = ["auto", "true", "yes"].contains(wt.lowercased()) ? "acp-\(cfg.name.lowercased())-\(String(format: "%06x", UInt32.random(in: 0...0xFFFFFF)))" : wt
            let (url, note) = await harness.team.createIsolatedDirectory(name: name, allowPlainDirectory: false)
            guard let url else { return "Error: cannot create worktree: \(note)" }
            cwd = url
            worktreeURL = url
        }
        let client: ACPAgentClient
        do { client = try await acquire(cfg, cwd: cwd) } catch {
            return "Error: \(error.localizedDescription)"
        }
        let state: ACPSessionState
        do {
            if let sid = req.sessionID?.trimmingCharacters(in: .whitespaces), !sid.isEmpty {
                if let existing = client.sessions[sid] {
                    if let owner = existing.rootSessionID, let rootSession, owner != rootSession { return "Error: session_id \(sid) belongs to another conversation" }
                    if existing.prompting { return "Error: session \(sid) is still working; wait for it or cancel it first" }
                    state = existing
                } else {
                    state = try await client.loadSession(sid, cwd: cwd, mcpServers: mcpServersJSON(for: cfg))
                }
            } else {
                state = try await client.newSession(cwd: cwd, mcpServers: mcpServersJSON(for: cfg))
            }
        } catch {
            return "Error: \(error.localizedDescription)"
        }
        state.rootSessionID = rootSession
        state.parent = parent
        state.resetTurn()
        let mode = req.mode ?? (cfg.defaultMode.isEmpty ? nil : cfg.defaultMode)
        if let mode, mode != state.currentMode {
            do { try await client.setMode(state.id, mode) } catch { harness.log("acp:\(cfg.name)", "切换模式 \(mode) 失败：\(error.localizedDescription)") }
        }

        let h = SubagentHandle(id: SubagentHandle.newID(), name: "acp:\(cfg.name)", kind: .acp,
                               title: req.title ?? String(prompt.prefix(60)), mode: "external", model: cfg.name,
                               profile: nil, parentSessionID: rootSession)
        h.acpAgent = cfg.name
        h.acpSessionID = state.id
        h.worktree = worktreeURL
        h.timeoutSeconds = min(max(harness.settings.subagentTimeoutSeconds, 30), 7200)
        if let t = parent.toolUseID { h.toolUseIDs.append(t) }
        h.transcript.append("👤 \(prompt)")
        state.handle = h
        h.cancelAction = { [weak self, weak client, weak state] in
            guard let self, let client, let state else { return }
            self.cancel(client, state)
        }
        harness.registerSubagent(h)
        harness.log(h.name, "委派：\(h.title.prefix(80))")
        let started = Date()
        let work = Task<String, Error> { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.runPrompt(client, state, prompt: prompt, handle: h, started: started)
        }
        return try await harness.superviseSubagent(h, work: work, background: req.background, parent: parent)
    }

    private func runPrompt(_ client: ACPAgentClient, _ state: ACPSessionState, prompt: String, handle h: SubagentHandle, started: Date) async throws -> String {
        var stop = "error"
        var errorText: String? = nil
        defer {
            let record = ACPAuditRecord(agent: client.config.name, sessionID: state.id, startedAt: started,
                                        duration: Date().timeIntervalSince(started), toolCalls: state.toolCallCount,
                                        filesChanged: state.filesChanged, stopReason: stop, error: errorText)
            audit.append(record)
            if audit.count > 200 { audit.removeFirst(audit.count - 200) }
            harness.log(h.name, "结束：\(stop)，用时 \(Int(record.duration)) 秒，工具调用 \(record.toolCalls) 次，改动文件 \(record.filesChanged.count) 个\(errorText.map { "，错误：\($0)" } ?? "")")
            onChange?()
        }
        do {
            stop = try await client.prompt(state, text: prompt)
        } catch {
            errorText = error.localizedDescription
            throw error
        }
        if !state.text.isEmpty { h.transcript.append("🤖 \(state.text)") }
        if stop == "cancelled" || state.cancelled {
            h.status = h.timedOut ? "timeout" : "cancelled"
        } else if stop == "refusal" {
            h.status = "failed"
        }
        var body = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty { body = "(no text output)" }
        let output = harness.compactor.persistLargeOutput("acp_\(state.id)_\(Int(started.timeIntervalSince1970))", body)
        var footer = "stop_reason=\(stop), tool_calls=\(state.toolCallCount), duration=\(Int(Date().timeIntervalSince(started)))s"
        if !state.filesChanged.isEmpty { footer += ", files_changed=" + state.filesChanged.prefix(20).joined(separator: ", ") }
        return output + "\n[" + footer + "]"
    }

    func cancel(_ client: ACPAgentClient, _ state: ACPSessionState) {
        guard state.prompting else { return }
        client.cancel(state)
        let grace = cancelGrace
        Task { @MainActor [weak self, weak client, weak state] in
            try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
            guard let self, let client, let state, state.prompting else { return }
            self.harness.log("acp:\(client.config.name)", "取消后未在 \(Int(grace)) 秒内结束，强制终止进程")
            client.shutdown()
        }
    }

    // MARK: Agent -> client requests

    private func session(_ client: ACPAgentClient, _ params: JSONValue) throws -> ACPSessionState {
        guard let sid = params["sessionId"]?.stringValue, let s = client.sessions[sid] else {
            throw ACPError.rpc(code: -32602, message: "unknown sessionId")
        }
        return s
    }

    func handleRequest(_ client: ACPAgentClient, method: String, params: JSONValue) async throws -> JSONValue {
        switch method {
        case "session/request_permission": return try await requestPermission(client, params)
        case "fs/read_text_file": return try await readTextFile(client, params)
        case "fs/write_text_file": return try await writeTextFile(client, params)
        case "terminal/create": return try await terminalCreate(client, params)
        case "terminal/output": return try terminalOutput(client, params)
        case "terminal/wait_for_exit": return try await terminalWait(client, params)
        case "terminal/kill":
            let t = try terminal(client, params)
            t.task?.cancel()
            return .object([:])
        case "terminal/release":
            let t = try terminal(client, params)
            t.task?.cancel()
            client.terminals[t.id] = nil
            return .object([:])
        default:
            throw ACPError.rpc(code: -32601, message: "Method not found: \(method)")
        }
    }

    private func agentLabel(_ client: ACPAgentClient) -> String { "acp:\(client.config.name)" }

    /// Ask the user through the session-scoped approval UI; nil handler (headless) or timeout means "no".
    private func askUser(_ client: ACPAgentClient, _ s: ACPSessionState, grantKey: String, input: JSONValue, reason: String) async -> ApprovalAnswer {
        let scope = Harness.approvalScope(sessionID: s.rootSessionID, agentName: agentLabel(client))
        if harness.alwaysAllowed(scope: scope).contains(grantKey) { return .allowOnce }
        guard s.interactive, let handler = harness.approvalHandler else { return .deny }
        let req = ApprovalRequest(agentName: agentLabel(client), toolName: grantKey, input: input, reason: reason,
                                  sessionID: s.rootSessionID, workspacePath: harness.workspace.path)
        let ask = Task<ApprovalAnswer, Never> { @MainActor in await handler(req) }
        s.approvalTasks.append(ask)
        let timeout = approvalTimeout
        let timer = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            if !Task.isCancelled { ask.cancel() }
        }
        let answer = await ask.value
        timer.cancel()
        s.approvalTasks.removeAll { $0 == ask }
        if ask.isCancelled && answer != .allowOnce && answer != .allowAlways { return .deny }
        if answer == .allowAlways, let scope {
            harness.alwaysAllowedByScope[scope, default: []].insert(grantKey)
            harness.onAlwaysAllowedChange?()
        }
        return answer
    }

    private func requestPermission(_ client: ACPAgentClient, _ params: JSONValue) async throws -> JSONValue {
        let s = try session(client, params)
        let options: [(id: String, kind: String)] = (params["options"]?.arrayValue ?? []).compactMap { o in
            guard let id = o["optionId"]?.stringValue else { return nil }
            return (id, o["kind"]?.stringValue ?? "")
        }
        func pick(_ kinds: [String]) -> String? {
            for k in kinds { if let o = options.first(where: { $0.kind == k }) { return o.id } }
            return nil
        }
        let cancelled: JSONValue = ["outcome": ["outcome": "cancelled"]]
        func selected(_ id: String?) -> JSONValue {
            guard let id else { return cancelled }
            return ["outcome": ["outcome": "selected", "optionId": .string(id)]]
        }
        let allow = pick(["allow_once", "allow_always"])
        let allowAlways = pick(["allow_always", "allow_once"])
        let reject = pick(["reject_once", "reject_always"])
        if s.cancelled { return cancelled }
        let call = params["toolCall"] ?? .null
        let title = call["title"]?.stringValue ?? "操作"
        let kind = call["kind"]?.stringValue ?? "other"
        let readKinds: Set<String> = ["read", "search", "fetch", "think"]
        switch harness.settings.permissionMode {
        case .autoApprove:
            return selected(allow)
        case .readOnly:
            return selected(readKinds.contains(kind) ? allow : reject)
        default:
            break
        }
        var input: [String: JSONValue] = ["command": .string(title)]
        if let raw = call["rawInput"], !raw.isNull { input["input"] = raw }
        let answer = await askUser(client, s, grantKey: "acp:\(client.config.name):\(kind)", input: .object(input),
                                   reason: "外部智能体 \(client.config.name) 请求执行：\(title)")
        if s.cancelled { return cancelled }
        switch answer {
        case .allowOnce: return selected(allow)
        case .allowAlways, .allowCommandPrefix: return selected(allowAlways)
        case .deny: return selected(reject)
        }
    }

    private func checkPath(_ client: ACPAgentClient, _ s: ACPSessionState, tool: String, path: String, mutating: Bool) async throws {
        let scope = Harness.approvalScope(sessionID: s.rootSessionID, agentName: agentLabel(client))
        let policy = harness.makePermissionPolicy(scope: scope)
        switch policy.evaluate(tool: tool, input: ["path": .string(path)], cwd: s.cwd, mutating: mutating) {
        case .allow: return
        case .deny(let r): throw ACPError.rpc(code: -32000, message: "Permission denied: \(r)")
        case .ask(let r):
            let answer = await askUser(client, s, grantKey: tool, input: ["path": .string(path)], reason: "外部智能体 \(client.config.name)：\(r)")
            if answer == .deny { throw ACPError.rpc(code: -32000, message: "Permission denied by user") }
        }
    }

    private func absolutePath(_ params: JSONValue, _ s: ACPSessionState) throws -> URL {
        guard let p = params["path"]?.stringValue, !p.isEmpty else { throw ACPError.rpc(code: -32602, message: "path is required") }
        return PathTools.resolve(p, cwd: s.cwd).standardizedFileURL
    }

    private func readTextFile(_ client: ACPAgentClient, _ params: JSONValue) async throws -> JSONValue {
        let s = try session(client, params)
        let url = try absolutePath(params, s)
        try await checkPath(client, s, tool: "read_file", path: url.path, mutating: false)
        guard let data = FileManager.default.contents(atPath: url.path), let text = String(data: data, encoding: .utf8) else {
            throw ACPError.rpc(code: -32002, message: "Resource not found or not UTF-8: \(url.path)")
        }
        harness.recordFileObserved(url, agent: agentLabel(client))
        var content = text
        let line = params["line"]?.intValue
        let limit = params["limit"]?.intValue
        if line != nil || limit != nil {
            let lines = text.components(separatedBy: "\n")
            let start = min(max((line ?? 1) - 1, 0), lines.count)
            let end = limit.map { min(start + max($0, 0), lines.count) } ?? lines.count
            content = lines[start..<end].joined(separator: "\n")
        }
        return ["content": .string(content)]
    }

    private func writeTextFile(_ client: ACPAgentClient, _ params: JSONValue) async throws -> JSONValue {
        let s = try session(client, params)
        let url = try absolutePath(params, s)
        guard let content = params["content"]?.stringValue else { throw ACPError.rpc(code: -32602, message: "content is required") }
        try await checkPath(client, s, tool: "write_file", path: url.path, mutating: true)
        let before = harness.settings.checkpointsEnabled ? harness.checkpoints.captureFile(url) : nil
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            throw ACPError.rpc(code: -32603, message: error.localizedDescription)
        }
        if harness.settings.checkpointsEnabled {
            _ = harness.checkpoints.recordSingleFileMutation(
                url: url, before: before, sessionID: s.rootSessionID,
                anchorMessageCount: s.parent.flatMap { harness.anchorMessageCount(for: $0) },
                agentName: agentLabel(client), toolName: "fs/write_text_file")
        }
        harness.recordFileObserved(url, agent: agentLabel(client))
        if !s.filesChanged.contains(url.path) { s.filesChanged.append(url.path) }
        return .object([:])
    }

    private func terminal(_ client: ACPAgentClient, _ params: JSONValue) throws -> ACPTerminal {
        guard let id = params["terminalId"]?.stringValue, let t = client.terminals[id] else {
            throw ACPError.rpc(code: -32602, message: "unknown terminalId")
        }
        return t
    }

    private func terminalCreate(_ client: ACPAgentClient, _ params: JSONValue) async throws -> JSONValue {
        let s = try session(client, params)
        guard let command = params["command"]?.stringValue, !command.isEmpty else { throw ACPError.rpc(code: -32602, message: "command is required") }
        let args = (params["args"]?.arrayValue ?? []).compactMap { $0.stringValue }
        let envPrefix = (params["env"]?.arrayValue ?? []).compactMap { e -> String? in
            guard let n = e["name"]?.stringValue, n.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else { return nil }
            return "\(n)=\(MCPStdioClient.shellQuote(e["value"]?.stringValue ?? ""))"
        }
        let base = ([command] + args.map(MCPStdioClient.shellQuote)).joined(separator: " ")
        let full = (envPrefix + [base]).joined(separator: " ")
        let cwd = params["cwd"]?.stringValue.map { PathTools.resolve($0, cwd: s.cwd) } ?? s.cwd
        let scope = Harness.approvalScope(sessionID: s.rootSessionID, agentName: agentLabel(client))
        switch harness.makePermissionPolicy(scope: scope).evaluate(tool: "bash", input: ["command": .string(base)], cwd: cwd, mutating: true) {
        case .allow: break
        case .deny(let r): throw ACPError.rpc(code: -32000, message: "Permission denied: \(r)")
        case .ask(let r):
            let answer = await askUser(client, s, grantKey: "bash", input: ["command": .string(base)], reason: "外部智能体 \(client.config.name)：\(r)")
            if answer == .deny { throw ACPError.rpc(code: -32000, message: "Permission denied by user") }
        }
        let limit = params["outputByteLimit"]?.intValue ?? 0
        let t = ACPTerminal(id: "term_" + String(format: "%08x", UInt32.random(in: 0...UInt32.max)), command: base, outputByteLimit: limit)
        let sandbox = harness.sandboxConfig(for: cwd, bypass: false)
        let track = harness.settings.checkpointsEnabled && !InvestigationStallTracker.isReadOnlyShell(base)
        let beforeTree = track ? harness.checkpoints.captureWorkspaceTree() : [:]
        let timeout = harness.background.timeout
        let label = agentLabel(client)
        let anchor = s.parent.flatMap { harness.anchorMessageCount(for: $0) }
        let rootSession = s.rootSessionID
        t.task = Task { @MainActor [weak self, weak t] in
            let r = await ShellRunner.run(full, cwd: cwd, timeout: timeout, sandbox: sandbox)
            t?.result = r
            if track, let self {
                self.harness.checkpoints.recordWorkspaceMutation(beforeTree: beforeTree, sessionID: rootSession, anchorMessageCount: anchor,
                                                                 agentName: label, toolName: "terminal", commandPreview: base)
            }
            return r
        }
        client.terminals[t.id] = t
        s.toolCallCount += 0
        harness.log(label, "终端：\(base.prefix(120))")
        return ["terminalId": .string(t.id)]
    }

    private static func exitStatus(_ r: ShellResult?) -> JSONValue {
        guard let r else { return .null }
        return ["exitCode": r.exitCode.map { .number(Double($0)) } ?? .null, "signal": r.timedOut ? "SIGTERM" : .null]
    }

    private func terminalOutput(_ client: ACPAgentClient, _ params: JSONValue) throws -> JSONValue {
        let t = try terminal(client, params)
        let (text, truncated) = t.output()
        var o: [String: JSONValue] = ["output": .string(text), "truncated": .bool(truncated)]
        if t.result != nil { o["exitStatus"] = Self.exitStatus(t.result) }
        return .object(o)
    }

    private func terminalWait(_ client: ACPAgentClient, _ params: JSONValue) async throws -> JSONValue {
        let t = try terminal(client, params)
        let r = await t.task?.value
        return Self.exitStatus(r ?? t.result)
    }
}
