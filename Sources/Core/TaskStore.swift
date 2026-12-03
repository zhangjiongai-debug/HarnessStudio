import Foundation

struct AgentTask: Codable, Equatable, Identifiable {
    var id: String
    var subject: String
    var description: String
    var status: String       // pending | in_progress | completed
    var owner: String?
    var blockedBy: [String]
    var worktree: String?
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
}

/// s10: file-backed task graph in `.tasks/task_xxxxxxxx.json` with dependency edges.
@MainActor
final class TaskStore {
    let directory: URL
    var onChange: (() -> Void)?

    init(directory: URL) { self.directory = directory }

    static func isValidID(_ id: String) -> Bool { id.range(of: #"^task_[0-9a-f]{8}$"#, options: .regularExpression) != nil }

    private func path(_ id: String) throws -> URL {
        guard Self.isValidID(id) else { throw ToolError("Invalid task ID: \(id)") }
        return directory.appendingPathComponent("\(id).json")
    }

    private var encoder: JSONEncoder {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601; return e
    }
    private var decoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }

    func exists(_ id: String) -> Bool { (try? path(id)).map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    func save(_ task: AgentTask) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var t = task; t.updatedAt = Date()
        try encoder.encode(t).write(to: try path(t.id), options: .atomic)
        onChange?()
    }

    func load(_ id: String) throws -> AgentTask {
        let p = try path(id)
        guard let data = try? Data(contentsOf: p) else { throw ToolError("Task \(id) not found") }
        return try decoder.decode(AgentTask.self, from: data)
    }

    func list() -> [AgentTask] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return files.filter { $0.pathExtension == "json" && Self.isValidID($0.deletingPathExtension().lastPathComponent) }
            .compactMap { try? decoder.decode(AgentTask.self, from: Data(contentsOf: $0)) }
            .sorted { $0.createdAt < $1.createdAt }
    }

    func create(subject: String, description: String = "") throws -> AgentTask {
        let s = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw ToolError("Task subject cannot be empty") }
        var id = ""
        repeat { id = "task_" + String(format: "%08x", UInt32.random(in: 0...UInt32.max)) } while exists(id)
        let t = AgentTask(id: id, subject: s, description: description, status: "pending", owner: nil, blockedBy: [])
        try save(t)
        return t
    }

    /// True when `id` (transitively) depends on `target`.
    func dependsOn(_ id: String, _ target: String, visited: Set<String> = []) -> Bool {
        if id == target { return true }
        if visited.contains(id) { return false }
        guard let t = try? load(id) else { return false }
        return t.blockedBy.contains { dependsOn($0, target, visited: visited.union([id])) }
    }

    func addDependencies(_ id: String, _ deps: [String]) throws -> AgentTask {
        var t = try load(id)
        for d in deps {
            guard exists(d) else { throw ToolError("Dependency \(d) not found") }
            if d == id { throw ToolError("A task cannot depend on itself") }
            if dependsOn(d, id) { throw ToolError("Adding \(d) would create a cycle") }
            if !t.blockedBy.contains(d) { t.blockedBy.append(d) }
        }
        try save(t)
        return t
    }

    func incompleteDependencies(_ t: AgentTask) -> [String] {
        t.blockedBy.filter { (try? load($0))?.status != "completed" }
    }

    func canStart(_ id: String) -> Bool {
        guard let t = try? load(id) else { return false }
        return t.status == "pending" && incompleteDependencies(t).isEmpty
    }

    func ownerInProgress(_ owner: String) -> AgentTask? { list().first { $0.owner == owner && $0.status == "in_progress" } }

    func claim(_ id: String, owner: String) throws -> String {
        var t = try load(id)
        if t.status != "pending" { return "Task \(id) is \(t.status), cannot claim" }
        if let o = t.owner { return "Task \(id) is already owned by \(o)" }
        if let cur = ownerInProgress(owner) { return "Owner \(owner) must complete \(cur.id) before claiming another task" }
        let blocked = incompleteDependencies(t)
        if !blocked.isEmpty { return "Blocked by: \(blocked.joined(separator: ", "))" }
        t.owner = owner; t.status = "in_progress"
        try save(t)
        return "Claimed \(t.id) (\(t.subject))"
    }

    func complete(_ id: String, owner: String) throws -> String {
        var t = try load(id)
        if t.status != "in_progress" { return "Task \(id) is \(t.status), cannot complete" }
        if t.owner != owner { return "Task \(id) is owned by \(t.owner ?? "nobody"), not \(owner); cannot complete" }
        t.status = "completed"
        try save(t)
        let unblocked = list().filter { $0.status == "pending" && !$0.blockedBy.isEmpty && canStart($0.id) }.map { $0.subject }
        var msg = "Completed \(t.id) (\(t.subject))"
        if !unblocked.isEmpty { msg += "\nUnblocked: \(unblocked.joined(separator: ", "))" }
        return msg
    }

    func reset(_ id: String) throws {
        var t = try load(id); t.status = "pending"; t.owner = nil; try save(t)
    }

    func delete(_ id: String) throws {
        try FileManager.default.removeItem(at: try path(id))
        for var t in list() where t.blockedBy.contains(id) { t.blockedBy.removeAll { $0 == id }; try save(t) }
        onChange?()
    }

    func render(_ t: AgentTask) -> String {
        let deps = t.blockedBy.isEmpty ? "" : " blockedBy=[\(t.blockedBy.joined(separator: ","))]"
        let owner = t.owner.map { " owner=\($0)" } ?? ""
        let wt = t.worktree.map { " worktree=\($0)" } ?? ""
        let ready = t.status == "pending" && incompleteDependencies(t).isEmpty ? " (ready)" : ""
        return "\(t.id) [\(t.status)] \(t.subject)\(owner)\(deps)\(wt)\(ready)"
    }

    func renderAll() -> String {
        let all = list()
        return all.isEmpty ? "No tasks." : all.map(render).joined(separator: "\n")
    }

    func detail(_ id: String) throws -> String {
        let t = try load(id)
        return JSONValue.parse(data: try encoder.encode(t))?.jsonString(pretty: true) ?? render(t)
    }
}
