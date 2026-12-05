import Foundation

struct ToolContext {
    var cwd: URL
    var agentName: String
    var depth: Int = 0
    var sessionID: UUID? = nil
    var rootSessionID: UUID? = nil
    var rootAgentName: String? = nil
}

struct ToolOutput {
    var text: String
    var images: [ImageRef] = []
    var isError: Bool = false

    static func text(_ s: String) -> ToolOutput {
        ToolOutput(text: s, images: [], isError: s.hasPrefix("Error:"))
    }
    static func error(_ s: String) -> ToolOutput {
        let msg = s.hasPrefix("Error:") ? s : "Error: \(s)"
        return ToolOutput(text: msg, images: [], isError: true)
    }
}

typealias ToolHandler = @MainActor (JSONValue, ToolContext) async throws -> String
typealias RichToolHandler = @MainActor (JSONValue, ToolContext) async throws -> ToolOutput

enum ToolCategory: String, Codable, Sendable {
    case core, planning, agents, skills, memory, tasks, background, schedule, team, mcp, workflow, goal
    var displayName: String {
        switch self {
        case .core: return "基础"
        case .planning: return "计划"
        case .agents: return "子智能体"
        case .skills: return "技能"
        case .memory: return "记忆"
        case .tasks: return "任务图"
        case .background: return "后台"
        case .schedule: return "定时"
        case .team: return "团队"
        case .mcp: return "MCP"
        case .workflow: return "工作流"
        case .goal: return "目标"
        }
    }
}

struct RegisteredTool {
    var spec: ToolSpec
    var category: ToolCategory
    /// Whether the tool changes state outside the conversation (used by read-only mode).
    var mutating: Bool
    var handler: RichToolHandler
}

struct ToolError: Error, LocalizedError {
    var message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

/// s02: one dispatch map. Adding a tool means registering one handler.
@MainActor
final class ToolRegistry {
    private(set) var order: [String] = []
    private(set) var tools: [String: RegisteredTool] = [:]

    func register(_ name: String, _ description: String, schema: JSONValue, category: ToolCategory = .core,
                  mutating: Bool = false, handler: @escaping ToolHandler) {
        registerRich(name, description, schema: schema, category: category, mutating: mutating) { input, ctx in
            ToolOutput.text(try await handler(input, ctx))
        }
    }

    func registerRich(_ name: String, _ description: String, schema: JSONValue, category: ToolCategory = .core,
                      mutating: Bool = false, handler: @escaping RichToolHandler) {
        if tools[name] == nil { order.append(name) }
        tools[name] = RegisteredTool(spec: ToolSpec(name: name, description: description, inputSchema: schema),
                                     category: category, mutating: mutating, handler: handler)
    }

    func unregister(where predicate: (String) -> Bool) {
        let removed = order.filter(predicate)
        for n in removed { tools[n] = nil }
        order.removeAll(where: predicate)
    }

    func specs(excluding: Set<String> = [], only: Set<String>? = nil) -> [ToolSpec] {
        order.compactMap { name in
            guard !excluding.contains(name) else { return nil }
            if let only, !only.contains(name) { return nil }
            return tools[name]?.spec
        }
    }

    func has(_ name: String) -> Bool { tools[name] != nil }

    func dispatchOutput(_ name: String, input: JSONValue, context: ToolContext) async -> ToolOutput {
        guard let tool = tools[name] else { return .error("Unknown tool '\(name)'") }
        do {
            var out = try await tool.handler(input, context)
            if out.text.hasPrefix("Error:") { out.isError = true }
            if out.isError { out.images = [] }
            return out
        } catch is CancellationError {
            return .error("cancelled")
        } catch {
            return .error(error.localizedDescription)
        }
    }

    func dispatch(_ name: String, input: JSONValue, context: ToolContext) async -> (String, Bool) {
        let out = await dispatchOutput(name, input: input, context: context)
        return (out.text, out.isError)
    }
}

// MARK: - Shell execution

struct ShellResult { var output: String; var exitCode: Int32?; var timedOut: Bool }

enum ShellRunner {
    static let maxCapture = 200_000

    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let extra = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"]
        let current = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = (extra + [current]).joined(separator: ":")
        env["TERM"] = "dumb"
        env["NO_COLOR"] = "1"
        return env
    }

    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var data = Data()
        var truncated = false
        var timedOut = false
        func append(_ d: Data) {
            lock.lock(); defer { lock.unlock() }
            if data.count < ShellRunner.maxCapture { data.append(d) } else { truncated = true }
        }
    }

    static func run(_ command: String, cwd: URL, timeout: TimeInterval = 120) async -> ShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", command]
        process.currentDirectoryURL = cwd
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        let box = Box()
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { box.append(d) }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<ShellResult, Never>) in
                process.terminationHandler = { p in
                    pipe.fileHandleForReading.readabilityHandler = nil
                    let rest = pipe.fileHandleForReading.readDataToEndOfFile()
                    if !rest.isEmpty { box.append(rest) }
                    box.lock.lock()
                    var text = String(decoding: box.data, as: UTF8.self)
                    let truncated = box.truncated, timedOut = box.timedOut
                    box.lock.unlock()
                    if truncated { text += "\n…(output truncated)" }
                    cont.resume(returning: ShellResult(output: text, exitCode: p.terminationStatus, timedOut: timedOut))
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    cont.resume(returning: ShellResult(output: "Error: \(error.localizedDescription)", exitCode: nil, timedOut: false))
                    return
                }
                if timeout > 0 {
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                        if process.isRunning {
                            box.lock.lock(); box.timedOut = true; box.lock.unlock()
                            process.terminate()
                        }
                    }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    static func format(_ r: ShellResult, timeout: TimeInterval) -> String {
        if r.timedOut { return "Error: Timeout (\(Int(timeout))s)\n" + String(r.output.suffix(5000)) }
        let out = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = out.isEmpty ? "(no output)" : String(out.prefix(50_000))
        if let code = r.exitCode, code != 0 { text += "\n[exit code \(code)]" }
        return text
    }
}

// MARK: - Paths & glob

enum PathTools {
    static func resolve(_ path: String, cwd: URL) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : cwd.appendingPathComponent(expanded)
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    static func isInside(_ url: URL, root: URL) -> Bool {
        let r = root.standardizedFileURL.resolvingSymlinksInPath().path
        let p = url.standardizedFileURL.resolvingSymlinksInPath().path
        return p == r || p.hasPrefix(r.hasSuffix("/") ? r : r + "/")
    }

    static func globRegex(_ pattern: String) -> NSRegularExpression? {
        var re = "^"
        let chars = Array(pattern)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "*" {
                if i + 1 < chars.count, chars[i + 1] == "*" {
                    if i + 2 < chars.count, chars[i + 2] == "/" { re += "(?:.*/)?"; i += 3; continue }
                    re += ".*"; i += 2; continue
                }
                re += "[^/]*"
            } else if c == "?" { re += "[^/]" }
            else if c == "{" { re += "(?:" }
            else if c == "}" { re += ")" }
            else if c == "," && pattern.contains("{") { re += "|" }
            else { re += NSRegularExpression.escapedPattern(for: String(c)) }
            i += 1
        }
        re += "$"
        return try? NSRegularExpression(pattern: re)
    }

    static func glob(_ pattern: String, root: URL, limit: Int = 200) -> [String] {
        guard let regex = globRegex(pattern) else { return [] }
        let includeHidden = pattern.contains("/.") || pattern.hasPrefix(".")
        let fm = FileManager.default
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                    options: includeHidden ? [] : [.skipsHiddenFiles]) else { return [] }
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        var out: [String] = []
        var visited = 0
        for case let url as URL in e {
            visited += 1
            if visited > 100_000 { break }
            let full = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard full.hasPrefix(rootPath) else { continue }
            var rel = String(full.dropFirst(rootPath.count))
            if rel.hasPrefix("/") { rel.removeFirst() }
            if ["node_modules", ".git", ".build"].contains(url.lastPathComponent) { e.skipDescendants() }
            let range = NSRange(rel.startIndex..., in: rel)
            if regex.firstMatch(in: rel, range: range) != nil { out.append(rel) }
            if out.count > limit * 5 { break }
        }
        return out.sorted()
    }
}
