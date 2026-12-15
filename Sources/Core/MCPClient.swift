import Foundation

struct MCPServerConfig: Codable, Identifiable, Equatable, Hashable {
    var id = UUID()
    var name: String
    var command: String
    var args: [String] = []
    var env: [String: String] = [:]
    var autoConnect: Bool = false
}

struct MCPToolInfo: Equatable {
    var name: String
    var description: String
    var inputSchema: JSONValue
}

enum MCPError: Error, LocalizedError {
    case notRunning, timeout(String), rpc(String), launch(String)
    var errorDescription: String? {
        switch self {
        case .notRunning: return "MCP 服务未运行"
        case .timeout(let m): return "MCP 请求超时：\(m)"
        case .rpc(let m): return "MCP 错误：\(m)"
        case .launch(let m): return "MCP 启动失败：\(m)"
        }
    }
}

/// s14: minimal MCP client over stdio (newline-delimited JSON-RPC 2.0).
final class MCPStdioClient: @unchecked Sendable {
    let config: MCPServerConfig
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var stopped = false
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private(set) var stderrLog = ""
    private(set) var serverInfo: JSONValue = .null
    var onExit: (@Sendable () -> Void)?

    init(config: MCPServerConfig) { self.config = config }

    var isRunning: Bool { process.isRunning }

    static func shellQuote(_ s: String) -> String {
        if s.range(of: #"^[A-Za-z0-9_@%+=:,./-]+$"#, options: .regularExpression) != nil { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    @MainActor func start() async throws {
        try Task.checkCancellation()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        let cmd = ([config.command] + config.args.map(Self.shellQuote)).joined(separator: " ")
        process.arguments = ["-lc", "exec " + cmd]
        var env = ShellRunner.environment
        for (k, v) in config.env { env[k] = v }
        process.environment = env
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { return }
            self?.receive(d)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self, !d.isEmpty else { return }
            self.lock.lock()
            self.stderrLog += String(decoding: d, as: UTF8.self)
            if self.stderrLog.count > 20_000 { self.stderrLog = String(self.stderrLog.suffix(10_000)) }
            self.lock.unlock()
        }
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.finishPending(MCPError.rpc("服务进程已退出"))
            self.onExit?()
        }
        do { try process.run() } catch { throw MCPError.launch(error.localizedDescription) }
        let result = try await request("initialize", params: [
            "protocolVersion": "2025-06-18",
            "capabilities": .object([:]),
            "clientInfo": ["name": "HarnessStudio", "version": "0.1.0"],
        ], timeout: 60)
        try Task.checkCancellation()
        serverInfo = result["serverInfo"] ?? .null
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    private func finishPending(_ error: Error) {
        lock.lock()
        stopped = true
        let waiting = pending
        pending.removeAll()
        lock.unlock()
        for c in waiting.values { c.resume(throwing: error) }
    }

    func stop() {
        finishPending(MCPError.notRunning)
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
    }

    private func send(_ message: JSONValue) throws {
        guard process.isRunning else { throw MCPError.notRunning }
        var data = message.jsonData()
        data.append(0x0A)
        try stdinPipe.fileHandleForWriting.write(contentsOf: data)
    }

    private func receive(_ data: Data) {
        lock.lock()
        buffer.append(data)
        var lines: [Data] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            lines.append(buffer.subdata(in: buffer.startIndex..<nl))
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        lock.unlock()
        for line in lines where !line.isEmpty { handle(line) }
    }

    private func handle(_ line: Data) {
        guard let msg = JSONValue.parse(data: line) else { return }
        if let method = msg["method"]?.stringValue {
            // Server → client request: answer pings, refuse anything else.
            if let id = msg["id"], !id.isNull {
                if method == "ping" { try? send(["jsonrpc": "2.0", "id": id, "result": .object([:])]) }
                else if method == "roots/list" { try? send(["jsonrpc": "2.0", "id": id, "result": ["roots": []]]) }
                else { try? send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not supported by client"]]) }
            }
            return
        }
        guard let id = msg["id"]?.intValue else { return }
        lock.lock()
        let cont = pending.removeValue(forKey: id)
        lock.unlock()
        guard let cont else { return }
        if let err = msg["error"], !err.isNull {
            cont.resume(throwing: MCPError.rpc(err["message"]?.stringValue ?? err.jsonString()))
        } else {
            cont.resume(returning: msg["result"] ?? .null)
        }
    }

    func request(_ method: String, params: JSONValue = .object([:]), timeout: TimeInterval = 120) async throws -> JSONValue {
        let id: Int = lock.withLock {
            let i = nextID
            nextID += 1
            return i
        }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSONValue, Error>) in
            lock.lock()
            guard !stopped else {
                lock.unlock()
                c.resume(throwing: MCPError.notRunning)
                return
            }
            pending[id] = c
            lock.unlock()
            do {
                try send(["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params])
            } catch {
                lock.lock(); let p = pending.removeValue(forKey: id); lock.unlock()
                p?.resume(throwing: error)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                self.lock.lock(); let p = self.pending.removeValue(forKey: id); self.lock.unlock()
                p?.resume(throwing: MCPError.timeout(method))
            }
        }
    }

    func listTools() async throws -> [MCPToolInfo] {
        var tools: [MCPToolInfo] = []
        var cursor: String?
        repeat {
            let params: JSONValue = cursor.map { .object(["cursor": .string($0)]) } ?? .object([:])
            let r = try await request("tools/list", params: params, timeout: 60)
            for t in r["tools"]?.arrayValue ?? [] {
                guard let n = t["name"]?.stringValue else { continue }
                tools.append(MCPToolInfo(name: n, description: t["description"]?.stringValue ?? "",
                                         inputSchema: t["inputSchema"] ?? Schema.object([:])))
            }
            cursor = r["nextCursor"]?.stringValue
        } while cursor != nil && !(cursor?.isEmpty ?? true)
        return tools
    }

    static func renderRichResult(_ r: JSONValue, imageStoreDir: URL? = nil) -> ToolOutput {
        var parts: [String] = []
        var images: [ImageRef] = []
        for c in r["content"]?.arrayValue ?? [] {
            switch c["type"]?.stringValue {
            case "text": parts.append(c["text"]?.stringValue ?? "")
            case "image":
                let mime = c["mimeType"]?.stringValue ?? ""
                if let dir = imageStoreDir, let b64 = c["data"]?.stringValue,
                   let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
                   let ref = try? ImageStore.ingest(data, into: dir) {
                    images.append(ref)
                    parts.append("[image \(ref.mediaType) \(ref.width)×\(ref.height)]")
                } else {
                    parts.append("[image \(mime)]")
                }
            case "resource": parts.append(c["resource"]?["text"]?.stringValue ?? "[resource \(c["resource"]?["uri"]?.stringValue ?? "")]")
            default: parts.append(c.jsonString())
            }
        }
        if parts.isEmpty, let s = r["structuredContent"], !s.isNull { parts.append(s.jsonString(pretty: true)) }
        let isErr = r["isError"]?.boolValue ?? false
        let text = parts.isEmpty ? "(no content)" : parts.joined(separator: "\n")
        return isErr ? .error(text) : ToolOutput(text: text, images: images, isError: false)
    }

    static func renderResult(_ r: JSONValue) -> (String, Bool) {
        let out = renderRichResult(r)
        return (out.isError && out.text.hasPrefix("Error: ") ? String(out.text.dropFirst("Error: ".count)) : out.text, out.isError)
    }

    func callToolRich(_ name: String, arguments: JSONValue, imageStoreDir: URL? = nil) async throws -> ToolOutput {
        let r = try await request("tools/call", params: ["name": .string(name), "arguments": arguments.objectValue != nil ? arguments : .object([:])], timeout: 600)
        return Self.renderRichResult(r, imageStoreDir: imageStoreDir)
    }

    func callTool(_ name: String, arguments: JSONValue) async throws -> (String, Bool) {
        let r = try await request("tools/call", params: ["name": .string(name), "arguments": arguments.objectValue != nil ? arguments : .object([:])], timeout: 600)
        return Self.renderResult(r)
    }

    var stderrTail: String { lock.lock(); defer { lock.unlock() }; return String(stderrLog.suffix(2000)) }
}

enum MCPNames {
    static func normalize(_ s: String) -> String {
        String(s.map { $0.isLetter && $0.isASCII || $0.isNumber && $0.isASCII || $0 == "_" || $0 == "-" ? $0 : "_" })
    }
    static func toolName(server: String, tool: String) -> String {
        String("mcp__\(normalize(server))__\(normalize(tool))".prefix(64))
    }
}

enum MCPConnectionState: Equatable {
    case disconnected, connecting, connected(Int), failed(String)
    var label: String {
        switch self {
        case .disconnected: return "未连接"
        case .connecting: return "连接中…"
        case .connected(let n): return "已连接 · \(n) 个工具"
        case .failed(let e): return "失败：\(e)"
        }
    }
}

/// Owns MCP connections and merges their tools into the shared tool pool.
@MainActor
final class MCPManager {
    var configs: [MCPServerConfig] = []
    private(set) var clients: [String: MCPStdioClient] = [:]
    private(set) var states: [String: MCPConnectionState] = [:]
    private(set) var tools: [String: [MCPToolInfo]] = [:]
    weak var registry: ToolRegistry?
    var onChange: (() -> Void)?

    func state(_ name: String) -> MCPConnectionState { states[name] ?? .disconnected }

    private var connecting: [String: Task<String, Never>] = [:]

    /// Only enabled servers are visible to connect_mcp in this harness.
    func apply(_ enabled: [MCPServerConfig]) {
        let previous = configs
        configs = enabled
        for old in previous where !enabled.contains(old) { disconnect(old.name) }
        for cfg in enabled where !previous.contains(cfg) { begin(cfg) }
    }

    func retry(_ name: String) {
        guard let cfg = configs.first(where: { $0.name == name }), clients[name] == nil else { return }
        begin(cfg)
    }

    @discardableResult
    func connect(_ name: String) async -> String {
        guard let cfg = configs.first(where: { $0.name == name }) else {
            return "Error: Unknown MCP server '\(name)'. Configured: \(configs.map { $0.name }.joined(separator: ", "))"
        }
        if let task = connecting[name] { return await task.value }
        if let c = clients[name], c.isRunning { return "Already connected to \(name) (\(tools[name]?.count ?? 0) tools)" }
        if clients[name] != nil { disconnect(name) }
        return await begin(cfg).value
    }

    // Reserve synchronously so a removal can cancel even before the task starts.
    @discardableResult
    private func begin(_ cfg: MCPServerConfig) -> Task<String, Never> {
        let name = cfg.name
        if let task = connecting[name] { return task }
        let client = MCPStdioClient(config: cfg)
        clients[name] = client
        states[name] = .connecting
        client.onExit = { [weak self, weak client] in
            Task { @MainActor in
                guard let self, let client, self.clients[name] === client,
                      self.connecting[name] == nil else { return }
                self.clear(name, failure: "服务进程已退出")
            }
        }
        let task = Task { @MainActor [weak self] () -> String in
            do {
                try await client.start()
                try Task.checkCancellation()
                let list = try await client.listTools()
                guard let self, self.clients[name] === client, client.isRunning else { throw MCPError.notRunning }
                self.connecting[name] = nil
                self.tools[name] = list
                self.states[name] = .connected(list.count)
                self.registerTools(server: name, client: client, list: list)
                self.onChange?()
                return "Connected \(name): " + list.map { MCPNames.toolName(server: name, tool: $0.name) }.joined(separator: ", ")
            } catch {
                guard let self, self.clients[name] === client else {
                    client.stop()
                    return "Error: MCP connection cancelled"
                }
                let tail = client.stderrTail
                self.clear(name, failure: error.localizedDescription + (tail.isEmpty ? "" : " — \(tail.suffix(300))"))
                return "Error: \(error.localizedDescription)"
            }
        }
        connecting[name] = task
        onChange?()
        return task
    }

    private func clear(_ name: String, failure: String? = nil) {
        let client = clients.removeValue(forKey: name)
        connecting.removeValue(forKey: name)?.cancel()
        if let list = tools.removeValue(forKey: name) {
            let names = Set(list.map { MCPNames.toolName(server: name, tool: $0.name) })
            registry?.unregister { names.contains($0) }
        }
        states[name] = failure.map(MCPConnectionState.failed)
        client?.stop()
        onChange?()
    }

    func disconnect(_ name: String) { clear(name) }

    func disconnectAll() {
        configs = []
        for name in Array(states.keys) { disconnect(name) }
    }

    private func registerTools(server: String, client: MCPStdioClient, list: [MCPToolInfo]) {
        guard let registry else { return }
        for t in list {
            let fullName = MCPNames.toolName(server: server, tool: t.name)
            let toolName = t.name
            registry.registerRich(fullName, "[MCP \(server)] \(t.description)", schema: t.inputSchema, category: .mcp, mutating: true) { input, ctx in
                try await client.callToolRich(toolName, arguments: input, imageStoreDir: ctx.cwd.appendingPathComponent(".task_outputs/images"))
            }
        }
    }
}
