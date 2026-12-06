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

    struct GrepOptions {
        var pattern: String
        var target: URL
        var root: URL
        var include: String? = nil
        var caseInsensitive: Bool = false
        var literal: Bool = false
        var contextLines: Int = 0
        var limit: Int = 100
    }

    static func grep(_ opts: GrepOptions) -> String {
        let rawPattern = opts.pattern
        guard !rawPattern.isEmpty else { return "Error: pattern is required" }
        let regexOptions: NSRegularExpression.Options = opts.caseInsensitive ? [.caseInsensitive] : []
        var fellBackToLiteral = false
        let regex: NSRegularExpression
        if opts.literal {
            guard let compiled = try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: rawPattern), options: regexOptions) else {
                return "Error: invalid search pattern"
            }
            regex = compiled
        } else if let compiled = try? NSRegularExpression(pattern: rawPattern, options: regexOptions) {
            regex = compiled
        } else if let fallback = try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: rawPattern), options: regexOptions) {
            regex = fallback
            fellBackToLiteral = true
        } else {
            return "Error: invalid regular expression '\(rawPattern)'"
        }

        let includeFilter: NSRegularExpression? = {
            guard let inc = opts.include?.trimmingCharacters(in: .whitespacesAndNewlines), !inc.isEmpty else { return nil }
            let normalized = inc.contains("/") ? inc : "**/\(inc)"
            return globRegex(normalized)
        }()

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: opts.target.path, isDirectory: &isDir) else {
            return "Error: path not found: \(opts.target.path)"
        }

        let rootPath = opts.root.standardizedFileURL.resolvingSymlinksInPath().path
        func displayPath(for fileURL: URL) -> String {
            let full = fileURL.standardizedFileURL.resolvingSymlinksInPath().path
            if full == rootPath { return fileURL.lastPathComponent }
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            if full.hasPrefix(prefix) { return String(full.dropFirst(prefix.count)) }
            return full
        }

        var candidateFiles: [URL] = []
        if isDir.boolValue {
            let includeHidden = (opts.include?.hasPrefix(".") == true) || (opts.include?.contains("/.") == true) || opts.target.lastPathComponent.hasPrefix(".")
            let skippedDirs: Set<String> = [".git", ".build", "node_modules", ".transcripts", ".task_outputs", "dist", "DerivedData"]
            if let enumerator = fm.enumerator(at: opts.target, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                                              options: includeHidden ? [] : [.skipsHiddenFiles]) {
                var visited = 0
                for case let url as URL in enumerator {
                    visited += 1
                    if visited > 100_000 { break }
                    let name = url.lastPathComponent
                    if skippedDirs.contains(name) {
                        enumerator.skipDescendants()
                        continue
                    }
                    let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                    if vals?.isDirectory == true { continue }
                    if let size = vals?.fileSize, size > 2_000_000 { continue }
                    if let includeFilter {
                        let rel = displayPath(for: url)
                        let range = NSRange(rel.startIndex..., in: rel)
                        if includeFilter.firstMatch(in: rel, range: range) == nil { continue }
                    }
                    candidateFiles.append(url)
                }
            }
            candidateFiles.sort { displayPath(for: $0) < displayPath(for: $1) }
        } else {
            candidateFiles = [opts.target]
        }

        let ctx = min(max(opts.contextLines, 0), 5)
        let cap = min(max(opts.limit, 1), 500)
        var outputLines: [String] = []
        if fellBackToLiteral {
            outputLines.append("(note: invalid regex '\(rawPattern)', matched literally)")
        }
        var totalMatches = 0
        var matchedFiles = 0

        func clipLine(_ line: String) -> String {
            line.count > 500 ? String(line.prefix(500)) + "…" : line
        }

        for fileURL in candidateFiles {
            guard let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]) else { continue }
            if data.isEmpty || data.prefix(4096).contains(0) { continue }
            guard let text = String(data: data, encoding: .utf8) else { continue }
            let lines = text.components(separatedBy: "\n")
            var matchedIndices: [Int] = []
            for (idx, line) in lines.enumerated() {
                let nsRange = NSRange(line.startIndex..., in: line)
                if regex.firstMatch(in: line, range: nsRange) != nil {
                    matchedIndices.append(idx)
                }
            }
            guard !matchedIndices.isEmpty else { continue }
            matchedFiles += 1
            let label = displayPath(for: fileURL)

            if totalMatches < cap {
                let allowedInFile = min(matchedIndices.count, cap - totalMatches)
                let slice = matchedIndices.prefix(allowedInFile)
                if ctx == 0 {
                    for idx in slice {
                        outputLines.append("\(label):\(idx + 1): \(clipLine(lines[idx]))")
                    }
                } else {
                    let matchSet = Set(slice)
                    var windows: [(Int, Int)] = []
                    for idx in slice {
                        let lo = max(0, idx - ctx)
                        let hi = min(lines.count - 1, idx + ctx)
                        if let last = windows.last, lo <= last.1 + 1 {
                            windows[windows.count - 1] = (last.0, max(last.1, hi))
                        } else {
                            windows.append((lo, hi))
                        }
                    }
                    for (wIdx, win) in windows.enumerated() {
                        if wIdx > 0 { outputLines.append("--") }
                        for i in win.0...win.1 {
                            let sep = matchSet.contains(i) ? ":" : "-"
                            outputLines.append("\(label)\(sep)\(i + 1)\(sep) \(clipLine(lines[i]))")
                        }
                    }
                }
            }
            totalMatches += matchedIndices.count
        }

        if totalMatches == 0 { return "(no matches)" }
        if totalMatches > cap {
            outputLines.append("... (\(totalMatches - cap) more matches across \(matchedFiles) files; narrow pattern, path, or include)")
        }
        return outputLines.joined(separator: "\n")
    }
}
