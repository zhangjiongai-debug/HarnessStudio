import Darwin
import Foundation

struct ToolContext {
    var cwd: URL
    var agentName: String
    var depth: Int = 0
    var sessionID: UUID? = nil
    var rootSessionID: UUID? = nil
    var rootAgentName: String? = nil
    /// The tool_use id of the call being dispatched (lets `task` link its live card to the call).
    var toolUseID: String? = nil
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
    case core, planning, agents, skills, memory, tasks, background, schedule, team, mcp, workflow, goal, browser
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
        case .browser: return "浏览器"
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

struct ShellResult {
    var output: String
    var exitCode: Int32?
    var timedOut: Bool
    var sandboxed: Bool = false
}

enum ShellRunner {
    static let maxCapture = 200_000

    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let extra = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"]
        let current = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = (extra + [current]).joined(separator: ":")
        env["TERM"] = "dumb"
        env["NO_COLOR"] = "1"
        env["HISTFILE"] = "/dev/null"
        env["SHELL_SESSIONS_DISABLE"] = "1"
        return env
    }

    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var data = Data()
        var truncated = false
        var timedOut = false
        var targetPgid: pid_t = 0
        func append(_ d: Data) {
            lock.lock(); defer { lock.unlock() }
            if data.count < ShellRunner.maxCapture { data.append(d) } else { truncated = true }
        }
    }

    private static func terminateProcessGroup(_ process: Process, targetPgid: pid_t, appPgid: pid_t) {
        let pid = process.processIdentifier
        if targetPgid > 1 && targetPgid != appPgid {
            _ = Darwin.kill(-targetPgid, SIGTERM)
        } else if process.isRunning {
            process.terminate()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) {
            if targetPgid > 1 && targetPgid != appPgid {
                _ = Darwin.kill(-targetPgid, SIGKILL)
            }
            if pid > 1 && process.isRunning {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }

    static func run(_ command: String, cwd: URL, timeout: TimeInterval = 120, sandbox: SandboxConfig? = nil) async -> ShellResult {
        let inv = TerminalSandbox.invocation(command: command, config: sandbox)
        let isSandboxed = inv.sandboxed
        let process = Process()
        process.executableURL = inv.executable
        process.arguments = inv.arguments
        process.currentDirectoryURL = cwd
        var env = environment
        if isSandboxed { env["HARNESS_SANDBOX"] = "1" }
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        let box = Box()
        let appPgid = Darwin.getpgrp()
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { box.append(d) }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<ShellResult, Never>) in
                process.terminationHandler = { p in
                    pipe.fileHandleForReading.readabilityHandler = nil
                    box.lock.lock()
                    let killGroupOnExit = box.timedOut
                    let pgid = box.targetPgid
                    box.lock.unlock()
                    if killGroupOnExit && pgid > 1 && pgid != appPgid {
                        _ = Darwin.kill(-pgid, SIGKILL)
                    }
                    let rest = pipe.fileHandleForReading.readDataToEndOfFile()
                    if !rest.isEmpty { box.append(rest) }
                    box.lock.lock()
                    var text = String(decoding: box.data, as: UTF8.self)
                    let truncated = box.truncated, timedOut = box.timedOut
                    box.lock.unlock()
                    if truncated { text += "\n…(output truncated)" }
                    cont.resume(returning: ShellResult(output: text, exitCode: p.terminationStatus, timedOut: timedOut, sandboxed: isSandboxed))
                }
                do {
                    try process.run()
                    let pid = process.processIdentifier
                    if pid > 1 {
                        let pgid: pid_t = (Darwin.setpgid(pid, pid) == 0) ? pid : Darwin.getpgid(pid)
                        box.lock.lock()
                        box.targetPgid = pgid
                        box.lock.unlock()
                    }
                } catch {
                    process.terminationHandler = nil
                    cont.resume(returning: ShellResult(output: "Error: \(error.localizedDescription)", exitCode: nil, timedOut: false, sandboxed: isSandboxed))
                    return
                }
                if timeout > 0 {
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                        box.lock.lock()
                        let pgid = box.targetPgid
                        let groupAlive = (pgid > 1 && pgid != appPgid && Darwin.kill(-pgid, 0) == 0)
                        if process.isRunning || groupAlive {
                            box.timedOut = true
                            box.lock.unlock()
                            terminateProcessGroup(process, targetPgid: pgid, appPgid: appPgid)
                        } else {
                            box.lock.unlock()
                        }
                    }
                }
            }
        } onCancel: {
            box.lock.lock()
            let pgid = box.targetPgid
            box.lock.unlock()
            terminateProcessGroup(process, targetPgid: pgid, appPgid: appPgid)
        }
    }

    static func format(_ r: ShellResult, timeout: TimeInterval) -> String {
        if r.timedOut { return "Error: Timeout (\(Int(timeout))s)\n" + String(r.output.suffix(5000)) }
        let out = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = out.isEmpty ? "(no output)" : String(out.prefix(50_000))
        if let code = r.exitCode, code != 0 {
            text += "\n[exit code \(code)]"
            if r.sandboxed && TerminalSandbox.looksLikeSandboxViolation(output: out, exitCode: code) {
                text += "\n[sandbox: command ran inside macOS Seatbelt sandbox (workspace-only write, no network). If this step genuinely requires network access, port binding, or host paths outside the workspace, retry ONLY that specific command with bypass_sandbox=true.]"
            }
        }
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
            let skippedDirs: Set<String> = [".git", ".build", "node_modules", ".transcripts", ".task_outputs", ".checkpoints", "dist", "DerivedData"]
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

// MARK: - Built-in key-free web_fetch

enum WebFetcher {
    static let maxDownloadBytes = 2_000_000
    static var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 30
        return URLSession(configuration: cfg)
    }()

    private static let blockedHosts: Set<String> = [
        "169.254.169.254",
        "metadata.google.internal",
        "metadata.goog",
        "100.100.100.200",
    ]

    static func fetch(urlString: String, maxChars: Int = 25_000, raw: Bool = false) async -> String {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return "Error: invalid URL '\(urlString)' (only http:// and https:// URLs are supported)"
        }
        if blockedHosts.contains(host) {
            return "Error: access to metadata host '\(host)' is blocked"
        }
        let cap = min(max(maxChars, 500), 100_000)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 25
        req.setValue("HarnessStudio/1.0 (+https://github.com/zhangjiongai-debug/HarnessStudio)", forHTTPHeaderField: "User-Agent")
        req.setValue("text/markdown, text/html, application/json, text/plain;q=0.9, */*;q=0.5", forHTTPHeaderField: "Accept")

        do {
            let (rawData, response) = try await session.data(for: req)
            let data = rawData.count > maxDownloadBytes ? rawData.prefix(maxDownloadBytes) : rawData[...]
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 200
            let contentType = (http?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            let finalURL = response.url?.absoluteString ?? trimmed

            if status >= 400 {
                let errPreview = String(decoding: data.prefix(600), as: UTF8.self)
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return errPreview.isEmpty
                    ? "Error: HTTP \(status) fetching \(finalURL)"
                    : "Error: HTTP \(status) fetching \(finalURL): \(errPreview)"
            }

            let binaryTypes = ["image/", "audio/", "video/", "application/pdf", "application/zip", "application/octet-stream", "application/gzip"]
            if binaryTypes.contains(where: { contentType.contains($0) }) || data.prefix(4096).contains(0) {
                return "Error: '\(finalURL)' returned binary content (\(contentType.isEmpty ? "binary" : contentType), \(rawData.count) bytes)"
            }

            let text = String(data: Data(data), encoding: .utf8)
                ?? String(data: Data(data), encoding: .isoLatin1)
                ?? String(decoding: data, as: UTF8.self)
            let looksLikeHTML = contentType.contains("html")
                || text.range(of: #"(?i)^\s*<(?:!doctype\s+html|html\b)"#, options: .regularExpression) != nil
            let rendered = (!raw && looksLikeHTML) ? htmlToText(text) : text.trimmingCharacters(in: .whitespacesAndNewlines)
            let total = rendered.count
            let body = total > cap ? String(rendered.prefix(cap)) + "\n…(truncated, total \(total) chars)" : rendered
            return "URL: \(finalURL)\nStatus: \(status)\n\n\(body)"
        } catch is CancellationError {
            return "Error: cancelled"
        } catch {
            return "Error: failed to fetch '\(trimmed)': \(error.localizedDescription)"
        }
    }

    static func htmlToText(_ html: String) -> String {
        var s = html
        var titleLine = ""
        if let titleRange = s.range(of: #"(?is)<title[^>]*>(.*?)</title>"#, options: .regularExpression) {
            let rawTitle = String(s[titleRange])
                .replacingOccurrences(of: #"(?is)^<title[^>]*>|</title>$"#, with: "", options: .regularExpression)
            let cleanTitle = decodeHTMLEntities(rawTitle)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTitle.isEmpty { titleLine = "# \(cleanTitle)\n\n" }
        }
        // Remove comments, script, style, noscript, svg, template blocks.
        let strippedBlocks = [
            #"(?is)<!--.*?-->"#,
            #"(?is)<script\b[^>]*>.*?</script>"#,
            #"(?is)<style\b[^>]*>.*?</style>"#,
            #"(?is)<noscript\b[^>]*>.*?</noscript>"#,
            #"(?is)<svg\b[^>]*>.*?</svg>"#,
            #"(?is)<template\b[^>]*>.*?</template>"#,
        ]
        for pat in strippedBlocks {
            s = s.replacingOccurrences(of: pat, with: " ", options: .regularExpression)
        }
        // Preserve basic structure for headings, list items, code blocks, and line/paragraph breaks.
        s = s.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)<li\b[^>]*>"#, with: "\n- ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)<h[1-6]\b[^>]*>"#, with: "\n\n## ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)<pre\b[^>]*>"#, with: "\n```\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)</pre>"#, with: "\n```\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)</(?:p|div|section|article|header|footer|main|aside|tr|blockquote|h[1-6]|ul|ol|table)>"#, with: "\n\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)</(?:td|th)>"#, with: "\t", options: .regularExpression)
        // Strip remaining tags.
        s = s.replacingOccurrences(of: #"(?is)<[^>]+>"#, with: "", options: .regularExpression)
        s = decodeHTMLEntities(s)
        s = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let cleanedLines = s.components(separatedBy: "\n").map { line in
            line.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }
        let joined = (titleLine + cleanedLines.joined(separator: "\n"))
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return joined
    }

    static func decodeHTMLEntities(_ input: String) -> String {
        var s = input
        let named: [(String, String)] = [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
            ("&mdash;", "—"), ("&ndash;", "–"), ("&hellip;", "…"), ("&copy;", "©"),
        ]
        for (entity, replacement) in named where s.contains(entity) {
            s = s.replacingOccurrences(of: entity, with: replacement)
        }
        if s.contains("&#"), let re = try? NSRegularExpression(pattern: #"&#(x?[0-9a-fA-F]+);"#) {
            let ns = s as NSString
            let matches = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() where match.numberOfRanges >= 2 {
                let codeStr = ns.substring(with: match.range(at: 1))
                let scalarVal: UInt32? = codeStr.lowercased().hasPrefix("x")
                    ? UInt32(codeStr.dropFirst(), radix: 16)
                    : UInt32(codeStr, radix: 10)
                if let v = scalarVal, let scalar = UnicodeScalar(v) {
                    s = (s as NSString).replacingCharacters(in: match.range, with: String(scalar))
                }
            }
        }
        return s
    }
}
