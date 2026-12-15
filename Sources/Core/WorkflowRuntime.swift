import Foundation
import CryptoKit

struct WorkflowStep: Codable, Equatable {
    var label: String
    var prompt: String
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
    var builtin: Bool? = nil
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

/// s16: run a saved orchestration through one tool call, journaled so it can resume.
@MainActor
final class WorkflowRuntime {
    let store: URL
    let workflowsDir: URL
    var agentCap = 200
    var concurrency = 6
    /// Tool-free model call for one workflow agent step.
    var agent: ((String) async throws -> String)?
    var onChange: (() -> Void)?
    private(set) var runs: [WorkflowRunSnapshot] = []

    private let enabled: Bool

    init(store: URL, workflowsDir: URL, enabled: Bool = true) {
        self.enabled = enabled
        self.store = store
        self.workflowsDir = workflowsDir
        if enabled { loadRuns() }
    }

    static let sample = WorkflowDefinition(
        name: "review-changes",
        description: "Review a change across correctness/security/performance/style, then verify the findings",
        phases: [
            WorkflowPhase(name: "Review", parallel: true, steps: ["correctness", "security", "performance", "style"].map { d in
                WorkflowStep(label: "audit:\(d)", prompt: "Review this change context for \(d) issues. Report only issues supported by the supplied text, as a short list. Say 'none' if there are none.\n\n{{args.changes}}")
            }),
            WorkflowPhase(name: "Verify", parallel: false, steps: [
                WorkflowStep(label: "verify", prompt: "Adversarially verify these review findings against the change context. Keep only findings that are real, sorted by severity (high, medium, low).\n\nChange context:\n{{args.changes}}\n\nFindings:\n{{phases.Review}}"),
            ]),
        ],
        output: "{{steps.verify}}",
        builtin: true)

    // Keep the actual source: imported JSON filenames need not match the name field.
    struct Entry: Identifiable {
        let definition: WorkflowDefinition
        let file: URL?
        let source: Data?
        var id: String { definition.name }
    }

    var entries: [Entry] {
        guard enabled else { return [] }
        var defs = [Entry(definition: Self.sample, file: nil, source: nil)]
        if let files = try? FileManager.default.contentsOfDirectory(at: workflowsDir, includingPropertiesForKeys: nil) {
            for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where f.pathExtension == "json" {
                if let data = try? Data(contentsOf: f),
                   let d = try? JSONDecoder().decode(WorkflowDefinition.self, from: data) {
                    defs.removeAll { $0.id == d.name }
                    defs.append(Entry(definition: d, file: f, source: data))
                }
            }
        }
        return defs
    }

    var definitions: [WorkflowDefinition] { entries.map(\.definition) }

    // Persisted running snapshots may be left behind after an interrupted launch.
    private var activeRuns = 0
    var isRunning: Bool { activeRuns > 0 }

    func trash(_ entry: Entry) throws {
        guard !isRunning else { throw ToolError("工作流正在运行，请稍后再删除") }
        guard entry.definition.builtin != true, let file = entry.file, file.pathExtension == "json",
              entries.first(where: { $0.id == entry.id })?.file == file else {
            throw ToolError("内置工作流或来源已变更，无法删除")
        }
        try DefinitionFile.trash(file, directories: [workflowsDir]) { data in
            data == entry.source
        }
        onChange?()
    }

    func save(_ def: WorkflowDefinition) throws {
        guard enabled else { throw ToolError("请先选择工作区") }
        try FileManager.default.createDirectory(at: workflowsDir, withIntermediateDirectories: true)
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var d = def; d.builtin = nil
        try e.encode(d).write(to: workflowsDir.appendingPathComponent("\(def.name).json"), options: .atomic)
        onChange?()
    }

    static func isValidName(_ n: String) -> Bool { n.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#, options: .regularExpression) != nil }
    static func isValidRunID(_ r: String) -> Bool { r.range(of: #"^wf_[A-Za-z0-9][A-Za-z0-9._-]{0,63}_[0-9a-f]{16}$"#, options: .regularExpression) != nil }

    static func key(kind: String, label: String, prompt: String) -> String {
        let digest = SHA256.hash(data: Data("\(kind)|\(label)|\(prompt)".utf8))
        return "\(kind)-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func render(_ template: String, args: JSONValue, steps: [String: String], phases: [String: [String]], item: String? = nil) -> String {
        var out = template
        let pattern = try! NSRegularExpression(pattern: #"\{\{\s*([A-Za-z0-9_.:\-\[\]]+)\s*\}\}"#)
        let ns = out as NSString
        var replacements: [(NSRange, String)] = []
        for m in pattern.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
            let token = ns.substring(with: m.range(at: 1))
            var value = ""
            if token == "args" { value = args.jsonString(pretty: true) }
            else if token == "item" { value = item ?? "" }
            else if token.hasPrefix("args.") { value = args[String(token.dropFirst(5))].map { $0.stringValue ?? $0.jsonString(pretty: true) } ?? "" }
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

    private func snapshotURL(_ runId: String) -> URL { store.appendingPathComponent("\(runId).json") }
    private func journalURL(_ runId: String) -> URL { store.appendingPathComponent("\(runId).journal.jsonl") }

    func loadRuns() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil) else { return }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        runs = files.filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("wf_") }
            .compactMap { try? d.decode(WorkflowRunSnapshot.self, from: Data(contentsOf: $0)) }
            .sorted { $0.startedAt > $1.startedAt }
    }

    private func persist(_ snap: WorkflowRunSnapshot) {
        try? FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601
        try? e.encode(snap).write(to: snapshotURL(snap.runId), options: .atomic)
        if let i = runs.firstIndex(where: { $0.runId == snap.runId }) { runs[i] = snap } else { runs.insert(snap, at: 0) }
        onChange?()
    }

    /// Returns a JSON summary for the model.
    func run(name: String, args: JSONValue = .object([:]), resumeFrom: String? = nil) async throws -> String {
        guard let def = definitions.first(where: { $0.name == name }) else {
            throw ToolError("unknown workflow '\(name)'. Available: \(definitions.map { $0.name }.joined(separator: ", "))")
        }
        guard let agent else { throw ProviderError.notConfigured("工作流没有可用模型") }
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)

        activeRuns += 1
        defer {
            activeRuns -= 1
            onChange?()
        }
        var cache: [String: String] = [:]
        var runArgs = args.objectValue != nil ? args : .object([:])
        let runId: String
        if let resumeFrom {
            guard Self.isValidRunID(resumeFrom) else { throw ToolError("invalid workflow runId") }
            guard let text = try? String(contentsOf: journalURL(resumeFrom), encoding: .utf8) else { throw ToolError("resume journal not found for \(resumeFrom)") }
            for (n, line) in text.components(separatedBy: "\n").enumerated() where !line.isEmpty {
                guard let rec = JSONValue.parse(line), let k = rec["key"]?.stringValue, let v = rec["value"]?.stringValue else {
                    throw ToolError("invalid resume journal record at line \(n + 1)")
                }
                cache[k] = v
            }
            if let old = runs.first(where: { $0.runId == resumeFrom }), args.objectValue?.isEmpty ?? true { runArgs = old.args }
            runId = resumeFrom
        } else {
            runId = "wf_\(def.name)_" + (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            try? "".write(to: journalURL(runId), atomically: true, encoding: .utf8)
        }
        guard let journal = try? FileHandle(forWritingTo: journalURL(runId)) else { throw ToolError("cannot open journal") }
        journal.seekToEndOfFile()
        defer { try? journal.close() }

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
                var jobs: [(String, String)] = []
                var items: [String?] = [nil]
                if let fe = phase.forEach {
                    let src = fe.hasPrefix("steps.") ? steps[String(fe.dropFirst(6))] ?? "" : Self.render("{{\(fe)}}", args: runArgs, steps: steps, phases: phases)
                    let arr = MemoryStore.extractJSONArray(src)
                    items = arr.map { $0.stringValue ?? $0.jsonString() }
                }
                for (i, item) in items.enumerated() {
                    for s in phase.steps {
                        let label = item == nil ? s.label : "\(s.label)[\(i)]"
                        jobs.append((label, Self.render(s.prompt, args: runArgs, steps: steps, phases: phases, item: item)))
                    }
                }
                var outputs = [String](repeating: "", count: jobs.count)
                let parallel = phase.parallel ?? true
                var index = 0
                while index < jobs.count {
                    let batch = Array(index..<min(jobs.count, index + (parallel ? concurrency : 1)))
                    var fresh: [(Int, String, String)] = []
                    for j in batch {
                        let (label, prompt) = jobs[j]
                        let k = Self.key(kind: "agent", label: label, prompt: prompt)
                        if let cached = cache[k] {
                            outputs[j] = cached; snap.cachedAgents += 1
                            snap.progress.append("cached \(label)")
                        } else { fresh.append((j, label, prompt)) }
                    }
                    if snap.agents + fresh.count > agentCap { throw ToolError("agent() cap reached (\(agentCap))") }
                    let results: [(Int, Result<String, Error>)] = await withTaskGroup(of: (Int, Result<String, Error>).self) { group in
                        for (j, _, prompt) in fresh {
                            group.addTask { @MainActor in
                                do { return (j, .success(try await agent(prompt))) } catch { return (j, .failure(error)) }
                            }
                        }
                        var acc: [(Int, Result<String, Error>)] = []
                        for await r in group { acc.append(r) }
                        return acc
                    }
                    for (j, r) in results {
                        let (label, prompt) = jobs[j]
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
                            throw ToolError("step \(label) failed: \(e.localizedDescription)")
                        }
                    }
                    persist(snap)
                    index += batch.count
                }
                for (j, (label, _)) in jobs.enumerated() { steps[label] = outputs[j] }
                phases[phase.name] = jobs.enumerated().map { "### \($0.element.0)\n\(outputs[$0.offset])" }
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
            throw ToolError("workflow \(runId) failed: \(error.localizedDescription). Resume with resume_from_run_id=\(runId)")
        }
    }
}
