import Foundation
import CryptoKit

struct WorkflowStep: Codable, Equatable {
    var label: String
    var prompt: String
    /// Optional output token limit for this step (default 4000, at most 32000).
    var maxTokens: Int? = nil
}

struct WorkflowPhase: Codable, Equatable {
    var name: String
    var parallel: Bool? = true
    /// Optional fan-out: "steps.<label>" whose output is a JSON array; each step runs once per item ({{item}}).
    var forEach: String? = nil
    var steps: [WorkflowStep]
}

struct WorkflowDefinition: Codable, Equatable, Identifiable {
    var id: String { name }
    var name: String
    var description: String
    var phases: [WorkflowPhase]
    /// Template for the final result; defaults to the last phase's outputs.
    var output: String? = nil
}

struct WorkflowRunSnapshot: Codable, Equatable, Identifiable {
    var id: String { runId }
    var runId: String
    var workflowName: String
    var status: String // running | completed | failed
    var args: JSONValue
    var progress: [String]
    var result: String?
    var error: String?
    var agents: Int
    var cachedAgents: Int
    var startedAt = Date()
}

/// A workflows/*.json file that could not be used, with the reason.
struct WorkflowLoadIssue: Identifiable, Equatable {
    let file: URL
    let message: String
    var id: String { file.path }
}

/// A step stopped because the model hit its output limit (the text would be incomplete).
struct WorkflowStepTruncated: LocalizedError {
    var maxTokens: Int
    var errorDescription: String? {
        "输出被截断（达到 \(maxTokens) token 上限）。请在该步骤里设置更大的 maxTokens（最大 \(WorkflowRuntime.maxStepTokens)），或把任务拆小后续跑"
    }
}

/// s16: run a saved orchestration through one tool call, journaled so it can resume.
@MainActor
final class WorkflowRuntime {
    nonisolated static let defaultStepTokens = 4000
    nonisolated static let maxStepTokens = 32000

    let store: URL
    let workflowsDir: URL
    var agentCap = 200
    var concurrency = 6
    /// Largest rendered step prompt (and run args) in characters, so one oversized input fails fast with a clear error.
    var maxPromptChars = 100_000
    /// Tool-free model call for one workflow agent step: (prompt, max output tokens). Throw WorkflowStepTruncated when cut off.
    var agent: ((String, Int) async throws -> String)?
    var onChange: (() -> Void)?
    private(set) var runs: [WorkflowRunSnapshot] = []

    private let enabled: Bool

    init(store: URL, workflowsDir: URL, enabled: Bool = true) {
        self.enabled = enabled
        self.store = store
        self.workflowsDir = workflowsDir
        if enabled { loadRuns() }
    }

    // Keep the actual source: imported JSON filenames need not match the name field.
    struct Entry: Identifiable {
        let definition: WorkflowDefinition
        let file: URL
        let source: Data
        var id: String { definition.name }
    }

    /// Reads workflows/*.json once: usable definitions plus the files that were rejected and why.
    func scan() -> (entries: [Entry], issues: [WorkflowLoadIssue]) {
        guard enabled,
              let files = try? FileManager.default.contentsOfDirectory(at: workflowsDir, includingPropertiesForKeys: nil) else { return ([], []) }
        var entries: [Entry] = []
        var issues: [WorkflowLoadIssue] = []
        for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where f.pathExtension == "json" {
            guard let data = try? Data(contentsOf: f) else { issues.append(WorkflowLoadIssue(file: f, message: "无法读取文件")); continue }
            do {
                let d = try JSONDecoder().decode(WorkflowDefinition.self, from: data)
                let problems = Self.validate(d)
                if !problems.isEmpty { issues.append(WorkflowLoadIssue(file: f, message: problems.joined(separator: "；"))); continue }
                if let other = entries.first(where: { $0.definition.name == d.name }) {
                    issues.append(WorkflowLoadIssue(file: f, message: "名称「\(d.name)」与 \(other.file.lastPathComponent) 重复"))
                    continue
                }
                entries.append(Entry(definition: d, file: f, source: data))
            } catch {
                issues.append(WorkflowLoadIssue(file: f, message: Self.describeDecodeError(error)))
            }
        }
        return (entries, issues)
    }

    var entries: [Entry] { scan().entries }
    var issues: [WorkflowLoadIssue] { scan().issues }
    var definitions: [WorkflowDefinition] { entries.map(\.definition) }

    private static func describeDecodeError(_ error: Error) -> String {
        guard let e = error as? DecodingError else { return "不是有效的工作流 JSON" }
        func path(_ c: DecodingError.Context) -> String { c.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".") }
        switch e {
        case .keyNotFound(let k, let c): return "缺少字段「\((c.codingPath + [k]).map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: "."))」"
        case .typeMismatch(_, let c), .valueNotFound(_, let c): return "字段「\(path(c))」类型不对"
        case .dataCorrupted: return "JSON 格式不正确"
        @unknown default: return "不是有效的工作流 JSON"
        }
    }

    // Run ids currently executing in this process (a persisted "running" snapshot with no live run was interrupted).
    private var activeRunIDs: Set<String> = []
    var isRunning: Bool { !activeRunIDs.isEmpty }

    func trash(_ entry: Entry) throws {
        guard !isRunning else { throw ToolError("工作流正在运行，请稍后再删除") }
        guard entry.file.pathExtension == "json",
              entries.first(where: { $0.id == entry.id })?.file == entry.file else {
            throw ToolError("工作流来源已变更，请刷新后重试")
        }
        try DefinitionFile.trash(entry.file, directories: [workflowsDir]) { data in
            data == entry.source
        }
        onChange?()
    }

    func save(_ def: WorkflowDefinition) throws {
        guard enabled else { throw ToolError("请先选择工作区") }
        let problems = Self.validate(def)
        guard problems.isEmpty else { throw ToolError("工作流定义有误：" + problems.joined(separator: "；")) }
        try FileManager.default.createDirectory(at: workflowsDir, withIntermediateDirectories: true)
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try e.encode(def).write(to: workflowsDir.appendingPathComponent("\(def.name).json"), options: .atomic)
        onChange?()
    }

    /// Writes an editable starter definition under a free name and returns its file.
    @discardableResult
    func createTemplate() throws -> URL {
        guard enabled else { throw ToolError("请先选择工作区") }
        let taken = Set(entries.map { $0.definition.name }).union(
            ((try? FileManager.default.contentsOfDirectory(atPath: workflowsDir.path)) ?? []).map { ($0 as NSString).deletingPathExtension })
        var name = "new-workflow"
        var n = 2
        while taken.contains(name) { name = "new-workflow-\(n)"; n += 1 }
        let def = WorkflowDefinition(
            name: name, description: "描述这个工作流做什么",
            phases: [WorkflowPhase(name: "Run", parallel: false, steps: [WorkflowStep(label: "step1", prompt: "请处理下面的内容：\n\n{{args.input}}")])],
            output: "{{steps.step1}}")
        try save(def)
        return workflowsDir.appendingPathComponent("\(name).json")
    }

    static func isValidName(_ n: String) -> Bool { n.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#, options: .regularExpression) != nil }
    static func isValidRunID(_ r: String) -> Bool { r.range(of: #"^wf_[A-Za-z0-9][A-Za-z0-9._-]{0,63}_[0-9a-f]{16}$"#, options: .regularExpression) != nil }

    static func key(kind: String, label: String, prompt: String) -> String {
        let digest = SHA256.hash(data: Data("\(kind)|\(label)|\(prompt)".utf8))
        return "\(kind)-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Templates

    private static let placeholderPattern = try! NSRegularExpression(pattern: #"\{\{\s*([A-Za-z0-9_.:\-\[\]]+)\s*\}\}"#)
    private static let looseOpenPattern = try! NSRegularExpression(pattern: #"\{\{([^{}]*)\}\}"#)

    /// Looks up "a" or "a.b.c": the exact key first, then nested objects.
    static func argValue(_ args: JSONValue, _ path: String) -> JSONValue? {
        if let v = args[path] { return v }
        var cur: JSONValue? = args
        for part in path.split(separator: ".").map(String.init) { cur = cur?[part] }
        return cur
    }

    static func render(_ template: String, args: JSONValue, steps: [String: String], phases: [String: [String]], item: String? = nil) -> String {
        var out = template
        let ns = out as NSString
        var replacements: [(NSRange, String)] = []
        for m in placeholderPattern.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
            let token = ns.substring(with: m.range(at: 1))
            var value = ""
            if token == "args" { value = args.jsonString(pretty: true) }
            else if token == "item" { value = item ?? "" }
            else if token.hasPrefix("args.") { value = argValue(args, String(token.dropFirst(5))).map { $0.stringValue ?? $0.jsonString(pretty: true) } ?? "" }
            else if token.hasPrefix("steps.") { value = steps[String(token.dropFirst(6))] ?? "" }
            else if token.hasPrefix("phases.") {
                let name = String(token.dropFirst(7))
                value = (phases[name] ?? []).joined(separator: "\n\n---\n\n")
            } else { continue }
            replacements.append((m.range, value))
        }
        for (range, value) in replacements.reversed() { out = (out as NSString).replacingCharacters(in: range, with: value) }
        return out
    }

    /// Placeholder tokens that look like workflow references (args/steps/phases/item), including malformed ones.
    private static func referenceTokens(in template: String) -> [String] {
        let ns = template as NSString
        return looseOpenPattern.matches(in: template, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            let t = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let head = t.split(whereSeparator: { ".[".contains($0) || $0 == " " }).first.map(String.init) ?? t
            return ["args", "steps", "phases", "item"].contains(head) ? t : nil
        }
    }

    /// Names a workflow needs in args: every {{args.X}} in prompts, the output template and an args forEach.
    static func requiredArgs(_ def: WorkflowDefinition) -> [String] {
        var templates = def.phases.flatMap { $0.steps.map(\.prompt) }
        if let o = def.output { templates.append(o) }
        templates += def.phases.compactMap { $0.forEach.map { "{{\($0)}}" } }
        var names = Set<String>()
        for t in templates {
            let ns = t as NSString
            for m in placeholderPattern.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
                let token = ns.substring(with: m.range(at: 1))
                if token.hasPrefix("args.") { names.insert(String(token.dropFirst(5))) }
            }
        }
        return names.sorted()
    }

    static func missingArgs(_ def: WorkflowDefinition, args: JSONValue) -> [String] {
        requiredArgs(def).filter { name in
            guard let v = argValue(args, name) else { return true }
            if case .null = v { return true }
            if case .string(let s) = v { return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return false
        }
    }

    /// Args must be a JSON object; a JSON object given as text (common from models) is accepted.
    static func normalizeArgs(_ args: JSONValue) throws -> JSONValue {
        switch args {
        case .object: return args
        case .null: return .object([:])
        case .string(let s):
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { return .object([:]) }
            if let v = JSONValue.parse(t), v.objectValue != nil { return v }
            throw ToolError("args 必须是 JSON 对象，例如 {\"changes\": \"…\"}；收到的是一段无法解析为对象的文本")
        default:
            throw ToolError("args 必须是 JSON 对象，例如 {\"changes\": \"…\"}；收到的是\(kindName(args))")
        }
    }

    private static func kindName(_ v: JSONValue) -> String {
        switch v {
        case .array: return "数组"
        case .number: return "数字"
        case .bool: return "布尔值"
        case .string: return "文本"
        default: return "其他类型"
        }
    }

    /// Structural checks so a broken definition fails when loaded, not halfway through a run.
    static func validate(_ def: WorkflowDefinition) -> [String] {
        var problems: [String] = []
        if !isValidName(def.name) { problems.append("名称「\(def.name)」不合法（只能用字母、数字、. _ -，且以字母或数字开头，最长 64）") }
        if def.phases.isEmpty { problems.append("没有任何阶段（phases）") }
        var labels = Set<String>(), phaseNames = Set<String>()
        var earlierLabels = Set<String>(), earlierPhases = Set<String>()
        func check(_ template: String, where place: String, item: Bool) {
            for token in referenceTokens(in: template) {
                var ok = false
                if token == "args" || (token.hasPrefix("args.") && token.count > 5) { ok = true }
                else if token == "item" { ok = item; if !item { problems.append("\(place)使用了 {{item}}，但该阶段没有 forEach") ; continue } }
                else if token.hasPrefix("steps.") {
                    var l = String(token.dropFirst(6))
                    if l.hasSuffix("]"), let i = l.lastIndex(of: "[") { l = String(l[..<i]) }
                    ok = earlierLabels.contains(l)
                    if !ok { problems.append("\(place)引用了 {{\(token)}}，但前面的阶段里没有叫「\(l)」的步骤") ; continue }
                } else if token.hasPrefix("phases.") {
                    let n = String(token.dropFirst(7))
                    ok = earlierPhases.contains(n)
                    if !ok { problems.append("\(place)引用了 {{\(token)}}，但前面没有叫「\(n)」的阶段") ; continue }
                }
                if !ok { problems.append("\(place)的占位符 {{\(token)}} 写法不对") }
            }
        }
        for (pi, phase) in def.phases.enumerated() {
            let pname = phase.name.trimmingCharacters(in: .whitespaces)
            if pname.isEmpty { problems.append("第 \(pi + 1) 个阶段没有名称") }
            else if !phaseNames.insert(phase.name).inserted { problems.append("阶段名「\(phase.name)」重复") }
            if phase.steps.isEmpty { problems.append("阶段「\(phase.name)」没有步骤") }
            if let fe = phase.forEach {
                if fe.hasPrefix("steps.") {
                    let l = String(fe.dropFirst(6))
                    if !earlierLabels.contains(l) { problems.append("阶段「\(phase.name)」的 forEach 指向「\(l)」，但前面的阶段里没有这个步骤") }
                } else if !(fe.hasPrefix("args.") && fe.count > 5) {
                    problems.append("阶段「\(phase.name)」的 forEach 只能写 steps.<步骤> 或 args.<参数>")
                }
            }
            var thisLabels: [String] = []
            for s in phase.steps {
                let place = "步骤「\(s.label)」"
                if s.label.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("阶段「\(phase.name)」里有步骤没有 label"); continue }
                if !labels.insert(s.label).inserted { problems.append("步骤 label「\(s.label)」重复") }
                if s.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { problems.append("\(place)的 prompt 为空") }
                if let t = s.maxTokens, !(1...maxStepTokens).contains(t) { problems.append("\(place)的 maxTokens 必须在 1–\(maxStepTokens) 之间") }
                check(s.prompt, where: place, item: phase.forEach != nil)
                thisLabels.append(s.label)
            }
            earlierLabels.formUnion(thisLabels)
            earlierPhases.insert(phase.name)
        }
        if let o = def.output { check(o, where: "output 模板", item: false) }
        return problems
    }

    // MARK: Runs

    private func snapshotURL(_ runId: String) -> URL { store.appendingPathComponent("\(runId).json") }
    private func journalURL(_ runId: String) -> URL { store.appendingPathComponent("\(runId).journal.jsonl") }

    func loadRuns() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil) else { return }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601
        runs = files.filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("wf_") }
            .compactMap { try? d.decode(WorkflowRunSnapshot.self, from: Data(contentsOf: $0)) }
            .map { snap in
                // "running" with no live run in this process: the app quit or crashed mid-run. Mark it resumable.
                guard snap.status == "running", !activeRunIDs.contains(snap.runId) else { return snap }
                var s = snap
                s.status = "failed"
                s.error = "运行被中断（应用退出或崩溃），可以续跑"
                try? e.encode(s).write(to: snapshotURL(s.runId), options: .atomic)
                return s
            }
            .sorted { $0.startedAt > $1.startedAt }
    }

    private func persist(_ snap: WorkflowRunSnapshot) {
        try? FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601
        try? e.encode(snap).write(to: snapshotURL(snap.runId), options: .atomic)
        if let i = runs.firstIndex(where: { $0.runId == snap.runId }) { runs[i] = snap } else { runs.insert(snap, at: 0) }
        onChange?()
    }

    /// First JSON array in the text (whole text, or from the first "[" to the last "]"); nil when there is none.
    static func parseJSONArray(_ text: String) -> [JSONValue]? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let v = JSONValue.parse(t)?.arrayValue { return v }
        guard let start = t.firstIndex(of: "["), let end = t.lastIndex(of: "]"), start < end else { return nil }
        return JSONValue.parse(String(t[start...end]))?.arrayValue
    }

    /// Returns a JSON summary for the model.
    func run(name: String, args: JSONValue = .object([:]), resumeFrom: String? = nil) async throws -> String {
        let found = entries.first(where: { $0.definition.name == name })
        guard let def = found?.definition else {
            let names = definitions.map { $0.name }
            throw ToolError(names.isEmpty
                ? "未知工作流「\(name)」：当前工作区没有工作流（在 workflows/ 下放置 JSON 定义文件）"
                : "未知工作流「\(name)」。可用：\(names.joined(separator: ", "))")
        }
        guard let agent else { throw ProviderError.notConfigured("工作流没有可用模型") }

        var runArgs = try Self.normalizeArgs(args)
        var cache: [String: String] = [:]
        let runId: String
        if let resumeFrom {
            guard Self.isValidRunID(resumeFrom), resumeFrom.hasPrefix("wf_\(def.name)_") else {
                throw ToolError("runId 无效，或不是工作流「\(def.name)」的运行：\(resumeFrom)")
            }
            guard !activeRunIDs.contains(resumeFrom) else { throw ToolError("这次运行仍在进行中，不能同时续跑") }
            guard let text = try? String(contentsOf: journalURL(resumeFrom), encoding: .utf8) else { throw ToolError("找不到 \(resumeFrom) 的续跑日志") }
            // A torn line (crash mid-write) only costs a cache miss, so unreadable records are skipped.
            for line in text.components(separatedBy: "\n") where !line.isEmpty {
                guard let rec = JSONValue.parse(line), let k = rec["key"]?.stringValue, let v = rec["value"]?.stringValue else { continue }
                cache[k] = v
            }
            // No new args: reuse the original run's, so the prompts (and therefore the cache keys) stay identical.
            if runArgs.objectValue?.isEmpty ?? true, let old = runs.first(where: { $0.runId == resumeFrom }) { runArgs = old.args }
            runId = resumeFrom
        } else {
            runId = "wf_\(def.name)_" + (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        }

        let missing = Self.missingArgs(def, args: runArgs)
        if !missing.isEmpty {
            let all = Self.requiredArgs(def)
            let example = "{" + all.map { "\"\($0)\": \"…\"" }.joined(separator: ", ") + "}"
            throw ToolError("工作流「\(def.name)」缺少必填参数：\(missing.joined(separator: ", "))。需要的参数：\(all.joined(separator: ", "))；请把它们放进 args（JSON 对象），例如 \(example)")
        }
        let argsSize = runArgs.jsonString().count
        if argsSize > maxPromptChars {
            throw ToolError("参数太大（\(argsSize) 字符，上限 \(maxPromptChars)）。请缩小输入，例如只传需要的部分或分批运行")
        }

        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        if resumeFrom == nil { try? "".write(to: journalURL(runId), atomically: true, encoding: .utf8) }
        guard let journal = try? FileHandle(forWritingTo: journalURL(runId)) else { throw ToolError("无法打开运行日志") }
        let end = journal.seekToEndOfFile()
        if end > 0 { // never append onto a torn last line
            if let r = try? FileHandle(forReadingFrom: journalURL(runId)) {
                try? r.seek(toOffset: end - 1)
                if r.readData(ofLength: 1) != Data("\n".utf8) { journal.write(Data("\n".utf8)) }
                try? r.close()
            }
        }
        defer { try? journal.close() }

        activeRunIDs.insert(runId)
        defer {
            activeRunIDs.remove(runId)
            onChange?()
        }

        var snap = WorkflowRunSnapshot(runId: runId, workflowName: def.name, status: "running", args: runArgs, progress: [], result: nil, error: nil, agents: 0, cachedAgents: 0)
        persist(snap)

        var steps: [String: String] = [:]
        var phases: [String: [String]] = [:]
        var lastPhaseOutputs: [String] = []
        do {
            for phase in def.phases {
                snap.progress.append("phase \(phase.name)")
                persist(snap)
                // Expand fan-out.
                var items: [String?] = [nil]
                if let fe = phase.forEach {
                    let src = fe.hasPrefix("steps.") ? steps[String(fe.dropFirst(6))] ?? "" : Self.render("{{\(fe)}}", args: runArgs, steps: steps, phases: phases)
                    guard let arr = Self.parseJSONArray(src) else {
                        let head = src.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)
                        throw ToolError("阶段「\(phase.name)」的 forEach 来源 \(fe) 的输出不是 JSON 数组：\(head)")
                    }
                    items = arr.map { $0.stringValue ?? $0.jsonString() }
                    if items.isEmpty {
                        snap.progress.append("phase \(phase.name) skipped (empty list)")
                        phases[phase.name] = []
                        lastPhaseOutputs = []
                        continue
                    }
                }
                var jobs: [(label: String, prompt: String, tokens: Int)] = []
                for (i, item) in items.enumerated() {
                    for s in phase.steps {
                        let label = item == nil ? s.label : "\(s.label)[\(i)]"
                        let prompt = Self.render(s.prompt, args: runArgs, steps: steps, phases: phases, item: item)
                        if prompt.count > maxPromptChars {
                            throw ToolError("步骤「\(label)」的提示词有 \(prompt.count) 字符，超过上限 \(maxPromptChars)。请缩小输入或把任务拆小")
                        }
                        jobs.append((label, prompt, s.maxTokens ?? Self.defaultStepTokens))
                    }
                }
                if jobs.count > agentCap - snap.agents {
                    throw ToolError("阶段「\(phase.name)」需要 \(jobs.count) 次模型调用，超过单次运行上限 \(agentCap)")
                }
                var outputs = [String](repeating: "", count: jobs.count)
                let parallel = phase.parallel ?? true
                var index = 0
                while index < jobs.count {
                    let batch = Array(index..<min(jobs.count, index + (parallel ? concurrency : 1)))
                    var fresh: [(Int, String, String, Int)] = []
                    for j in batch {
                        let (label, prompt, tokens) = jobs[j]
                        let k = Self.key(kind: "agent", label: label, prompt: prompt)
                        if let cached = cache[k] {
                            outputs[j] = cached; snap.cachedAgents += 1
                            snap.progress.append("cached \(label)")
                        } else { fresh.append((j, label, prompt, tokens)) }
                    }
                    if snap.agents + fresh.count > agentCap { throw ToolError("单次运行最多 \(agentCap) 次模型调用") }
                    let results: [(Int, Result<String, Error>)] = await withTaskGroup(of: (Int, Result<String, Error>).self) { group in
                        for (j, _, prompt, tokens) in fresh {
                            group.addTask { @MainActor in
                                do {
                                    let text = try await agent(prompt, tokens)
                                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ToolError("模型返回了空内容") }
                                    return (j, .success(text))
                                } catch { return (j, .failure(error)) }
                            }
                        }
                        var acc: [(Int, Result<String, Error>)] = []
                        for await r in group { acc.append(r) }
                        return acc
                    }
                    // Journal every success first, so a failing sibling never costs finished work on resume.
                    var firstFailure: String?
                    for (j, r) in results.sorted(by: { $0.0 < $1.0 }) {
                        let (label, prompt, _) = jobs[j]
                        switch r {
                        case .success(let text):
                            outputs[j] = text
                            snap.agents += 1
                            let k = Self.key(kind: "agent", label: label, prompt: prompt)
                            cache[k] = text
                            let line = JSONValue.object(["key": .string(k), "value": .string(text)]).jsonString() + "\n"
                            journal.write(Data(line.utf8))
                            snap.progress.append("done \(label)")
                        case .failure(let e):
                            if firstFailure == nil { firstFailure = "步骤「\(label)」失败：\(e.localizedDescription)" }
                        }
                    }
                    persist(snap)
                    if let firstFailure { throw ToolError(firstFailure) }
                    index += batch.count
                }
                for (j, job) in jobs.enumerated() { steps[job.label] = outputs[j] }
                phases[phase.name] = jobs.enumerated().map { "### \($0.element.label)\n\(outputs[$0.offset])" }
                lastPhaseOutputs = outputs
            }
            let result = def.output.map { Self.render($0, args: runArgs, steps: steps, phases: phases) } ?? lastPhaseOutputs.joined(separator: "\n\n")
            snap.status = "completed"
            snap.result = result
            persist(snap)
            return JSONValue.object(["runId": .string(runId), "status": "completed", "agents": .number(Double(snap.agents)),
                                     "cached": .number(Double(snap.cachedAgents)), "result": .string(result)]).jsonString(pretty: true)
        } catch {
            snap.status = "failed"
            snap.error = error.localizedDescription
            persist(snap)
            throw ToolError("工作流 \(runId) 运行失败：\(error.localizedDescription)。修复后可用 resume_from_run_id=\(runId) 续跑（已完成的步骤会复用）")
        }
    }
}
