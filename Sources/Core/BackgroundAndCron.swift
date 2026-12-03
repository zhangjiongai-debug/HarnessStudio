import Foundation

// MARK: - s11 Background tasks

struct BackgroundJob: Identifiable, Equatable {
    var id: String
    var command: String
    var agentName: String
    var status: String  // running | completed | failed | timeout | cancelled
    var output: String = ""
    var exitCode: Int32?
    var startedAt = Date()
    var finishedAt: Date?
    var notified = false
}

@MainActor
final class BackgroundManager {
    private(set) var jobs: [String: BackgroundJob] = [:]
    private var order: [String] = []
    private var tasks: [String: Task<Void, Never>] = [:]
    var timeout: TimeInterval = 1800
    var onChange: (() -> Void)?
    /// Called when a job finishes, so an idle session can be woken.
    var onFinish: ((BackgroundJob) -> Void)?

    var all: [BackgroundJob] { order.compactMap { jobs[$0] } }
    var runningCount: Int { jobs.values.filter { $0.status == "running" }.count }

    func start(command: String, cwd: URL, agentName: String) -> String {
        let id = "bg_" + String(format: "%06x", UInt32.random(in: 0...0xFFFFFF))
        jobs[id] = BackgroundJob(id: id, command: command, agentName: agentName, status: "running")
        order.append(id)
        onChange?()
        let timeout = self.timeout
        tasks[id] = Task { [weak self] in
            let r = await ShellRunner.run(command, cwd: cwd, timeout: timeout)
            guard let self else { return }
            var job = self.jobs[id]!
            if job.status == "cancelled" { return }
            job.status = r.timedOut ? "timeout" : (r.exitCode == 0 ? "completed" : "failed")
            job.exitCode = r.exitCode
            job.output = ShellRunner.format(r, timeout: timeout)
            job.finishedAt = Date()
            self.jobs[id] = job
            self.tasks[id] = nil
            self.onChange?()
            self.onFinish?(job)
        }
        return id
    }

    func cancel(_ id: String) {
        guard var job = jobs[id], job.status == "running" else { return }
        tasks[id]?.cancel()
        job.status = "cancelled"; job.finishedAt = Date(); job.notified = true
        jobs[id] = job
        onChange?()
    }

    /// Finished results not yet delivered to the model (for `agentName`, or all when nil).
    func collect(for agentName: String? = nil) -> [String] {
        var out: [String] = []
        for id in order {
            guard var job = jobs[id], job.status != "running", !job.notified else { continue }
            if let agentName, job.agentName != agentName { continue }
            job.notified = true
            jobs[id] = job
            out.append("[\(job.id)] \(job.status) (exit \(job.exitCode.map(String.init) ?? "-")): \(job.command)\n\(job.output.prefix(4000))")
        }
        if !out.isEmpty { onChange?() }
        return out
    }

    func describe(_ id: String?) -> String {
        if let id, let j = jobs[id] {
            return "[\(j.id)] \(j.status): \(j.command)\n\(j.status == "running" ? "(still running)" : String(j.output.prefix(20000)))"
        }
        if all.isEmpty { return "No background jobs." }
        return all.map { "[\($0.id)] \($0.status): \($0.command)" }.joined(separator: "\n")
    }
}

// MARK: - s12 Cron scheduler

struct CronJob: Codable, Identifiable, Equatable {
    var id: String
    var cron: String
    var prompt: String
    var recurring: Bool
    var durable: Bool
    var lastFired: String?
    var createdAt = Date()
}

enum Cron {
    static func fieldMatches(_ field: String, _ value: Int) -> Bool {
        if field == "*" { return true }
        if field.contains(",") { return field.split(separator: ",").contains { fieldMatches(String($0).trimmingCharacters(in: .whitespaces), value) } }
        if field.hasPrefix("*/"), let step = Int(field.dropFirst(2)), step > 0 { return value % step == 0 }
        if field.contains("/") {
            let parts = field.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2, let step = Int(parts[1]), step > 0 else { return false }
            let range = parts[0].split(separator: "-").compactMap { Int($0) }
            guard range.count == 2, value >= range[0], value <= range[1] else { return false }
            return (value - range[0]) % step == 0
        }
        if field.contains("-") {
            let r = field.split(separator: "-", maxSplits: 1).compactMap { Int($0) }
            return r.count == 2 && r[0] <= value && value <= r[1]
        }
        return Int(field) == value
    }

    static func matches(_ expr: String, _ date: Date, calendar: Calendar = .current) -> Bool {
        let f = expr.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard f.count == 5 else { return false }
        let c = calendar.dateComponents([.minute, .hour, .day, .month, .weekday], from: date)
        let weekday = (c.weekday ?? 1) - 1 // Sunday = 0
        guard fieldMatches(f[0], c.minute ?? 0), fieldMatches(f[1], c.hour ?? 0), fieldMatches(f[3], c.month ?? 1) else { return false }
        let dayOK = fieldMatches(f[2], c.day ?? 1)
        let wdOK = fieldMatches(f[4], weekday) || (weekday == 0 && fieldMatches(f[4], 7))
        if f[2] == "*" && f[4] == "*" { return true }
        if f[2] == "*" { return wdOK }
        if f[4] == "*" { return dayOK }
        return dayOK || wdOK
    }

    static func validateField(_ field: String, _ lo: Int, _ hi: Int) -> String? {
        if field == "*" { return nil }
        for part in field.split(separator: ",", omittingEmptySubsequences: false).map(String.init) {
            if part.isEmpty { return "Empty list item in \(field)" }
            var base = part
            if let slash = part.firstIndex(of: "/") {
                guard let step = Int(part[part.index(after: slash)...]), step > 0 else { return "Invalid step: \(part)" }
                base = String(part[..<slash])
                if base == "*" { continue }
            }
            let nums = base.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
            guard (nums.count == 1 || nums.count == 2), nums.allSatisfy({ $0 != nil }) else { return "Invalid value: \(part)" }
            let vals = nums.map { $0! }
            if vals.contains(where: { $0 < lo || $0 > hi }) { return "Out of range \(lo)-\(hi): \(part)" }
            if vals.count == 2 && vals[0] > vals[1] { return "Invalid range: \(part)" }
        }
        return nil
    }

    static func validate(_ expr: String) -> String? {
        let f = expr.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard f.count == 5 else { return "Cron expression must have 5 fields (minute hour day month weekday)" }
        let bounds = [(0, 59), (0, 23), (1, 31), (1, 12), (0, 7)]
        for (i, field) in f.enumerated() { if let e = validateField(field, bounds[i].0, bounds[i].1) { return e } }
        return nil
    }

    static func minuteMarker(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: d)
    }
}

@MainActor
final class CronScheduler {
    let durableURL: URL
    private(set) var jobs: [CronJob] = []
    var onDue: ((CronJob) -> Void)?
    var onChange: (() -> Void)?
    private var timer: Timer?

    init(durableURL: URL) {
        self.durableURL = durableURL
        load()
    }

    func load() {
        guard let data = try? Data(contentsOf: durableURL) else { return }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        jobs = ((try? d.decode([CronJob].self, from: data)) ?? []).map { var j = $0; j.durable = true; return j }
    }

    func save() {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601
        try? e.encode(jobs.filter { $0.durable }).write(to: durableURL, options: .atomic)
        onChange?()
    }

    func schedule(cron: String, prompt: String, recurring: Bool = true, durable: Bool = true) throws -> CronJob {
        if let e = Cron.validate(cron) { throw ToolError(e) }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ToolError("Prompt cannot be empty") }
        var id = ""
        repeat { id = "cron_" + String(format: "%06x", UInt32.random(in: 0...0xFFFFFF)) } while jobs.contains { $0.id == id }
        let job = CronJob(id: id, cron: cron.trimmingCharacters(in: .whitespaces), prompt: prompt, recurring: recurring, durable: durable)
        jobs.append(job)
        save()
        return job
    }

    @discardableResult
    func cancel(_ id: String) -> String {
        guard jobs.contains(where: { $0.id == id }) else { return "Job \(id) not found" }
        jobs.removeAll { $0.id == id }
        save()
        return "Cancelled \(id)"
    }

    /// Returns jobs fired at `date` (also invokes `onDue`).
    @discardableResult
    func poll(at date: Date = Date()) -> [CronJob] {
        let marker = Cron.minuteMarker(date)
        var fired: [CronJob] = []
        for i in jobs.indices where jobs[i].lastFired != marker && Cron.matches(jobs[i].cron, date) {
            jobs[i].lastFired = marker
            fired.append(jobs[i])
        }
        guard !fired.isEmpty else { return [] }
        jobs.removeAll { j in !j.recurring && fired.contains { $0.id == j.id } }
        save()
        for j in fired { onDue?(j) }
        return fired
    }

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    func render() -> String {
        jobs.isEmpty ? "No cron jobs." : jobs.map { "\($0.id) [\($0.cron)] \($0.recurring ? "recurring" : "once")\($0.durable ? " durable" : ""): \($0.prompt.prefix(80))" }.joined(separator: "\n")
    }
}
