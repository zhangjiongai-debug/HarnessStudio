import CryptoKit
import Darwin
import Foundation

// MARK: - Unified Diff Engine

enum DiffLineKind: String, Codable, Equatable, Sendable {
    case context
    case added
    case removed
}

struct DiffLine: Identifiable, Equatable, Sendable {
    let id: Int
    var kind: DiffLineKind
    var oldLine: Int?
    var newLine: Int?
    var text: String
}

struct DiffHunk: Identifiable, Equatable, Sendable {
    let id: Int
    var header: String
    var lines: [DiffLine]
}

enum FileChangeKind: String, Codable, Equatable, Sendable {
    case added
    case modified
    case deleted
    case renamed

    var badgeText: String {
        switch self {
        case .added: return "新增"
        case .modified: return "修改"
        case .deleted: return "删除"
        case .renamed: return "重命名"
        }
    }

    var shortCode: String {
        switch self {
        case .added: return "A"
        case .modified: return "M"
        case .deleted: return "D"
        case .renamed: return "R"
        }
    }
}

struct FileUnifiedDiff: Identifiable, Equatable, Sendable {
    var id: String { path + ":" + kind.rawValue }
    var path: String
    var oldPath: String? = nil
    var kind: FileChangeKind
    var isBinary: Bool = false
    var addedLines: Int = 0
    var removedLines: Int = 0
    var hunks: [DiffHunk] = []
    var truncated: Bool = false
}

enum UnifiedDiff {
    static let maxDPCells = 1_600_000
    static let maxRenderedLinesPerHunk = 600

    static func isBinaryData(_ data: Data) -> Bool {
        if data.isEmpty { return false }
        if data.prefix(8192).contains(0) { return true }
        return String(data: data, encoding: .utf8) == nil
    }

    static func splitLines(_ data: Data?) -> [String] {
        guard let data, !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return [] }
        var normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if normalized.hasSuffix("\n") { normalized.removeLast() }
        if normalized.isEmpty { return [] }
        return normalized.components(separatedBy: "\n")
    }

    /// Computes a unified diff with context hunks and line numbers directly in Swift (works without Git).
    static func compute(path: String, oldData: Data?, newData: Data?, contextLines: Int = 3) -> FileUnifiedDiff {
        let kind: FileChangeKind = {
            if oldData == nil && newData != nil { return .added }
            if oldData != nil && newData == nil { return .deleted }
            return .modified
        }()

        if (oldData.map(isBinaryData) ?? false) || (newData.map(isBinaryData) ?? false) {
            return FileUnifiedDiff(path: path, kind: kind, isBinary: true)
        }

        let oldLines = splitLines(oldData)
        let newLines = splitLines(newData)
        if oldLines == newLines {
            return FileUnifiedDiff(path: path, kind: kind)
        }

        // Trim identical leading and trailing lines before running LCS so typical edits in large files stay O(delta).
        var prefixCount = 0
        let minCount = min(oldLines.count, newLines.count)
        while prefixCount < minCount && oldLines[prefixCount] == newLines[prefixCount] {
            prefixCount += 1
        }
        var suffixCount = 0
        while suffixCount < (minCount - prefixCount)
            && oldLines[oldLines.count - 1 - suffixCount] == newLines[newLines.count - 1 - suffixCount] {
            suffixCount += 1
        }

        let midOld = Array(oldLines[prefixCount..<(oldLines.count - suffixCount)])
        let midNew = Array(newLines[prefixCount..<(newLines.count - suffixCount)])

        enum EditOp {
            case equal(String)
            case delete(String)
            case insert(String)
        }

        var ops: [EditOp] = []
        ops.reserveCapacity(oldLines.count + newLines.count)
        for i in 0..<prefixCount { ops.append(.equal(oldLines[i])) }

        var wasTruncated = false
        let cells = midOld.count * midNew.count
        if midOld.isEmpty {
            for line in midNew { ops.append(.insert(line)) }
        } else if midNew.isEmpty {
            for line in midOld { ops.append(.delete(line)) }
        } else if cells <= maxDPCells {
            let n = midOld.count
            let m = midNew.count
            let rowStride = m + 1
            var dp = [Int](repeating: 0, count: (n + 1) * rowStride)
            for i in Swift.stride(from: n - 1, through: 0, by: -1) {
                let row = i * rowStride
                let nextRow = (i + 1) * rowStride
                let a = midOld[i]
                for j in Swift.stride(from: m - 1, through: 0, by: -1) {
                    if a == midNew[j] {
                        dp[row + j] = dp[nextRow + j + 1] + 1
                    } else {
                        let down = dp[nextRow + j]
                        let right = dp[row + j + 1]
                        dp[row + j] = down >= right ? down : right
                    }
                }
            }
            var i = 0, j = 0
            while i < n && j < m {
                if midOld[i] == midNew[j] {
                    ops.append(.equal(midOld[i]))
                    i += 1; j += 1
                } else if dp[(i + 1) * rowStride + j] >= dp[i * rowStride + j + 1] {
                    ops.append(.delete(midOld[i]))
                    i += 1
                } else {
                    ops.append(.insert(midNew[j]))
                    j += 1
                }
            }
            while i < n { ops.append(.delete(midOld[i])); i += 1 }
            while j < m { ops.append(.insert(midNew[j])); j += 1 }
        } else {
            // Very large wholesale replacement fallback: emit bounded delete + insert block without quadratic stall.
            for line in midOld { ops.append(.delete(line)) }
            for line in midNew { ops.append(.insert(line)) }
            if midOld.count + midNew.count > maxRenderedLinesPerHunk {
                wasTruncated = true
            }
        }

        for i in (oldLines.count - suffixCount)..<oldLines.count {
            ops.append(.equal(oldLines[i]))
        }

        // Assign 1-based old/new line numbers and count total +/- lines.
        var rawLines: [DiffLine] = []
        rawLines.reserveCapacity(ops.count)
        var oldIdx = 1
        var newIdx = 1
        var added = 0
        var removed = 0
        var nextLineID = 1
        for op in ops {
            switch op {
            case .equal(let t):
                rawLines.append(DiffLine(id: nextLineID, kind: .context, oldLine: oldIdx, newLine: newIdx, text: t))
                oldIdx += 1; newIdx += 1
            case .delete(let t):
                rawLines.append(DiffLine(id: nextLineID, kind: .removed, oldLine: oldIdx, newLine: nil, text: t))
                oldIdx += 1; removed += 1
            case .insert(let t):
                rawLines.append(DiffLine(id: nextLineID, kind: .added, oldLine: nil, newLine: newIdx, text: t))
                newIdx += 1; added += 1
            }
            nextLineID += 1
        }

        // Group changed indices into context windows.
        let ctx = max(0, contextLines)
        var changedIndices: [Int] = []
        for (idx, line) in rawLines.enumerated() where line.kind != .context {
            changedIndices.append(idx)
        }
        guard !changedIndices.isEmpty else {
            return FileUnifiedDiff(path: path, kind: kind, addedLines: added, removedLines: removed)
        }

        var windows: [(Int, Int)] = []
        for idx in changedIndices {
            let lo = max(0, idx - ctx)
            let hi = min(rawLines.count - 1, idx + ctx)
            if let last = windows.last, lo <= last.1 + 1 {
                windows[windows.count - 1] = (last.0, max(last.1, hi))
            } else {
                windows.append((lo, hi))
            }
        }

        var hunks: [DiffHunk] = []
        for (hIdx, win) in windows.enumerated() {
            var slice = Array(rawLines[win.0...win.1])
            let oldStart = slice.compactMap(\.oldLine).first ?? (slice.first?.newLine ?? 1)
            let newStart = slice.compactMap(\.newLine).first ?? (slice.first?.oldLine ?? 1)
            let oldCount = slice.filter { $0.kind != .added }.count
            let newCount = slice.filter { $0.kind != .removed }.count
            let header = "@@ -\(oldCount == 0 ? 0 : oldStart),\(oldCount) +\(newCount == 0 ? 0 : newStart),\(newCount) @@"
            if slice.count > maxRenderedLinesPerHunk {
                slice = Array(slice.prefix(maxRenderedLinesPerHunk))
                wasTruncated = true
            }
            hunks.append(DiffHunk(id: hIdx + 1, header: header, lines: slice))
        }

        return FileUnifiedDiff(
            path: path,
            kind: kind,
            isBinary: false,
            addedLines: added,
            removedLines: removed,
            hunks: hunks,
            truncated: wasTruncated
        )
    }

    /// Fast +/- line counter used when recording checkpoints.
    static func lineStats(oldData: Data?, newData: Data?) -> (added: Int, removed: Int) {
        let diff = compute(path: "", oldData: oldData, newData: newData, contextLines: 0)
        return (diff.addedLines, diff.removedLines)
    }

    /// Parses unified `git diff` / `git show` output into `[FileUnifiedDiff]` models.
    static func parseGitPatch(_ patch: String, fallbackPath: String? = nil, fallbackKind: FileChangeKind = .modified) -> [FileUnifiedDiff] {
        let trimmed = patch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if let fallbackPath {
                return [FileUnifiedDiff(path: fallbackPath, kind: fallbackKind)]
            }
            return []
        }

        var files: [FileUnifiedDiff] = []
        var current: FileUnifiedDiff? = nil
        var currentHunkHeader: String? = nil
        var currentHunkLines: [DiffLine] = []
        var oldCursor = 1
        var newCursor = 1
        var nextHunkID = 1
        var nextLineID = 1

        func flushHunk() {
            guard let header = currentHunkHeader else { return }
            current?.hunks.append(DiffHunk(id: nextHunkID, header: header, lines: currentHunkLines))
            nextHunkID += 1
            currentHunkHeader = nil
            currentHunkLines = []
        }

        func flushFile() {
            flushHunk()
            if let f = current {
                files.append(f)
            }
            current = nil
            nextHunkID = 1
        }

        let rawLines = patch.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for line in rawLines {
            if line.hasPrefix("diff --git ") {
                flushFile()
                let parts = parseDiffGitHeader(line)
                current = FileUnifiedDiff(
                    path: parts.newPath ?? fallbackPath ?? "unknown",
                    oldPath: (parts.oldPath != parts.newPath) ? parts.oldPath : nil,
                    kind: fallbackKind
                )
                continue
            }
            if current == nil {
                current = FileUnifiedDiff(path: fallbackPath ?? "unknown", kind: fallbackKind)
            }
            if currentHunkHeader == nil {
                if line.hasPrefix("new file mode") {
                    current?.kind = .added
                    continue
                }
                if line.hasPrefix("deleted file mode") {
                    current?.kind = .deleted
                    continue
                }
                if line.hasPrefix("rename from ") {
                    current?.kind = .renamed
                    current?.oldPath = String(line.dropFirst("rename from ".count))
                    continue
                }
                if line.hasPrefix("rename to ") {
                    current?.kind = .renamed
                    current?.path = String(line.dropFirst("rename to ".count))
                    continue
                }
                if line.hasPrefix("Binary files ") || line.hasPrefix("GIT binary patch") {
                    current?.isBinary = true
                    continue
                }
                if line.hasPrefix("--- ") || line.hasPrefix("+++ ") || line.hasPrefix("index ") || line.hasPrefix("similarity index") {
                    continue
                }
            }
            if line.hasPrefix("@@ ") {
                flushHunk()
                currentHunkHeader = line
                let nums = parseHunkHeader(line)
                oldCursor = nums.oldStart
                newCursor = nums.newStart
                continue
            }
            guard currentHunkHeader != nil else { continue }
            if line.hasPrefix("\\ No newline at end of file") { continue }
            if currentHunkLines.count >= maxRenderedLinesPerHunk {
                current?.truncated = true
                continue
            }
            if line.hasPrefix("+") {
                currentHunkLines.append(DiffLine(id: nextLineID, kind: .added, oldLine: nil, newLine: newCursor, text: String(line.dropFirst())))
                newCursor += 1
                current?.addedLines += 1
                nextLineID += 1
            } else if line.hasPrefix("-") {
                currentHunkLines.append(DiffLine(id: nextLineID, kind: .removed, oldLine: oldCursor, newLine: nil, text: String(line.dropFirst())))
                oldCursor += 1
                current?.removedLines += 1
                nextLineID += 1
            } else if line.hasPrefix(" ") {
                currentHunkLines.append(DiffLine(id: nextLineID, kind: .context, oldLine: oldCursor, newLine: newCursor, text: String(line.dropFirst())))
                oldCursor += 1
                newCursor += 1
                nextLineID += 1
            }
        }
        flushFile()
        return files
    }

    private static func parseDiffGitHeader(_ line: String) -> (oldPath: String?, newPath: String?) {
        // Format: diff --git a/foo/bar.swift b/foo/bar.swift
        let body = String(line.dropFirst("diff --git ".count))
        if let range = body.range(of: " b/") {
            var left = String(body[..<range.lowerBound])
            var right = String(body[range.upperBound...])
            if left.hasPrefix("\"") && left.hasSuffix("\"") { left = String(left.dropFirst().dropLast()) }
            if right.hasPrefix("\"") && right.hasSuffix("\"") { right = String(right.dropFirst().dropLast()) }
            if left.hasPrefix("a/") { left = String(left.dropFirst(2)) }
            return (left, right)
        }
        return (nil, nil)
    }

    private static func parseHunkHeader(_ line: String) -> (oldStart: Int, newStart: Int) {
        // Format: @@ -12,5 +14,8 @@ optional heading
        guard let re = try? NSRegularExpression(pattern: #"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@"#),
              let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let r1 = Range(m.range(at: 1), in: line),
              let r2 = Range(m.range(at: 2), in: line) else {
            return (1, 1)
        }
        return (max(1, Int(line[r1]) ?? 1), max(1, Int(line[r2]) ?? 1))
    }
}

// MARK: - Checkpoint Storage Layer

struct FileSnapshot: Codable, Equatable, Sendable {
    var sha256: String
    var size: Int
    var isExecutable: Bool = false
}

struct CheckpointFileChange: Codable, Equatable, Identifiable, Sendable {
    var id: String { absolutePath }
    var relativePath: String
    var absolutePath: String
    /// `nil` when the file did not exist prior to this checkpoint.
    var before: FileSnapshot?
    /// `nil` when the file was deleted in this checkpoint.
    var after: FileSnapshot?
    var addedLines: Int = 0
    var removedLines: Int = 0

    var kind: FileChangeKind {
        if before == nil && after != nil { return .added }
        if before != nil && after == nil { return .deleted }
        return .modified
    }
}

enum CheckpointKind: String, Codable, Equatable, Sendable {
    case tool
    case manual
    case autoBackup

    var label: String {
        switch self {
        case .tool: return "工具改动"
        case .manual: return "手动快照"
        case .autoBackup: return "回滚前备份"
        }
    }
}

struct CheckpointRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var createdAt: Date = Date()
    var sessionID: UUID? = nil
    /// Number of messages in `runner.messages` right before the user prompt turn that produced this checkpoint.
    var anchorMessageCount: Int? = nil
    var agentName: String = "lead"
    var toolName: String = ""
    var title: String
    var kind: CheckpointKind = .tool
    var changes: [CheckpointFileChange] = []
    /// Full workspace snapshot stored for manual checkpoints so restoring to a manual point restores all tracked files.
    var workspaceSnapshot: [String: FileSnapshot]? = nil

    var totalAddedLines: Int { changes.reduce(0) { $0 + $1.addedLines } }
    var totalRemovedLines: Int { changes.reduce(0) { $0 + $1.removedLines } }
}

struct SessionFileDiffSummary: Identifiable, Equatable, Sendable {
    var id: String { absolutePath }
    var relativePath: String
    var absolutePath: String
    var kind: FileChangeKind
    var baselineSnapshot: FileSnapshot?
    var addedLines: Int
    var removedLines: Int
    var touchCount: Int
    var lastUpdatedAt: Date
}

struct CheckpointRestoreResult: Equatable, Sendable {
    var restoredFiles: [URL]
    var deletedFiles: [URL]
    var backupCheckpointID: String?
    var anchorMessageCount: Int?
}

@MainActor
final class CheckpointStore {
    let workspace: URL
    let rootDir: URL
    var blobsDir: URL { rootDir.appendingPathComponent("blobs", isDirectory: true) }
    var indexURL: URL { rootDir.appendingPathComponent("index.json") }

    var maxCheckpoints: Int = 80
    var maxTrackedFileBytes: Int = 2_000_000
    var maxWorkspaceScanFiles: Int = 2_500

    private(set) var checkpoints: [CheckpointRecord] = []
    var onChange: (() -> Void)?
    var onFilesRestored: (([URL]) -> Void)?

    private struct CachedHash {
        var modTime: TimeInterval
        var size: Int
        var snapshot: FileSnapshot
    }
    private var hashCache: [String: CachedHash] = [:]

    nonisolated static let skippedDirectories: Set<String> = [
        ".git", ".build", "node_modules", ".checkpoints", ".transcripts",
        ".task_outputs", ".memory", ".tasks", ".runtime", ".mailboxes",
        ".worktrees", "dist", "DerivedData", ".swiftpm", "__pycache__", ".venv", "venv",
    ]

    init(workspace: URL, directory: URL? = nil) {
        let ws = workspace.standardizedFileURL.resolvingSymlinksInPath()
        self.workspace = ws
        self.rootDir = (directory ?? ws.appendingPathComponent(".checkpoints", isDirectory: true)).standardizedFileURL
        load()
    }

    func load() {
        guard let data = try? Data(contentsOf: indexURL) else {
            checkpoints = []
            return
        }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        checkpoints = (try? d.decode([CheckpointRecord].self, from: data)) ?? []
    }

    func save() {
        try? FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        if let data = try? e.encode(checkpoints) {
            try? data.write(to: indexURL, options: .atomic)
        }
        onChange?()
    }

    func displayRelativePath(for url: URL) -> String {
        let full = url.standardizedFileURL.resolvingSymlinksInPath().path
        let wsPath = workspace.path
        let prefix = wsPath.hasSuffix("/") ? wsPath : wsPath + "/"
        if full.hasPrefix(prefix) {
            return String(full.dropFirst(prefix.count))
        }
        return full
    }

    /// Captures a single file on disk into the content-addressed blob store (`blobs/<sha256>`).
    /// Returns `nil` if the file does not exist, is a directory, or exceeds `maxTrackedFileBytes`.
    func captureFile(_ url: URL) -> FileSnapshot? {
        let fm = FileManager.default
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: canonical.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
        guard let attrs = try? fm.attributesOfItem(atPath: canonical.path),
              let fileSize = (attrs[.size] as? NSNumber)?.intValue,
              fileSize <= maxTrackedFileBytes else {
            return nil
        }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let posixPerm = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
        let isExec = (posixPerm & 0o111) != 0

        if let cached = hashCache[canonical.path],
           abs(cached.modTime - mtime) < 0.000_1,
           cached.size == fileSize,
           fm.fileExists(atPath: blobURL(for: cached.snapshot.sha256).path) {
            var snap = cached.snapshot
            snap.isExecutable = isExec
            return snap
        }

        guard let data = try? Data(contentsOf: canonical) else { return nil }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let dest = blobURL(for: hash)
        if !fm.fileExists(atPath: dest.path) {
            try? fm.createDirectory(at: blobsDir, withIntermediateDirectories: true)
            try? data.write(to: dest, options: .atomic)
        }
        let snap = FileSnapshot(sha256: hash, size: data.count, isExecutable: isExec)
        hashCache[canonical.path] = CachedHash(modTime: mtime, size: data.count, snapshot: snap)
        return snap
    }

    func blobURL(for sha256: String) -> URL {
        blobsDir.appendingPathComponent(sha256)
    }

    func blobData(for snapshot: FileSnapshot?) -> Data? {
        guard let snapshot else { return nil }
        return try? Data(contentsOf: blobURL(for: snapshot.sha256))
    }

    /// Scans trackable files inside `workspace` (skipping hidden runtime dirs, `.git`, `node_modules`, and files > 2MB).
    /// Returns a map keyed by canonical absolute file path.
    func captureWorkspaceTree() -> [String: FileSnapshot] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: workspace,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
            options: []
        ) else { return [:] }

        var tree: [String: FileSnapshot] = [:]
        var scanned = 0
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if Self.skippedDirectories.contains(name) || name == ".scheduled_tasks.json" {
                enumerator.skipDescendants()
                continue
            }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
            if values?.isSymbolicLink == true {
                if values?.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if values?.isDirectory == true { continue }
            if let size = values?.fileSize, size > maxTrackedFileBytes { continue }
            scanned += 1
            if scanned > maxWorkspaceScanFiles { break }
            let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
            if let snap = captureFile(canonical) {
                tree[canonical.path] = snap
            }
        }
        return tree
    }

    /// Records a checkpoint after `write_file` or `edit_file` mutates a single target file.
    @discardableResult
    func recordSingleFileMutation(
        url: URL,
        before: FileSnapshot?,
        sessionID: UUID?,
        anchorMessageCount: Int?,
        agentName: String,
        toolName: String,
        title: String? = nil
    ) -> CheckpointRecord? {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        let after = captureFile(canonical)
        guard before?.sha256 != after?.sha256 else { return nil }
        let stats = UnifiedDiff.lineStats(oldData: blobData(for: before), newData: blobData(for: after))
        let rel = displayRelativePath(for: canonical)
        let change = CheckpointFileChange(
            relativePath: rel,
            absolutePath: canonical.path,
            before: before,
            after: after,
            addedLines: stats.added,
            removedLines: stats.removed
        )
        let rec = CheckpointRecord(
            id: Self.makeID(),
            createdAt: Date(),
            sessionID: sessionID,
            anchorMessageCount: anchorMessageCount,
            agentName: agentName,
            toolName: toolName,
            title: title ?? "\(toolName) \(rel)",
            kind: .tool,
            changes: [change]
        )
        appendRecord(rec)
        return rec
    }

    /// Records a checkpoint for any workspace files created, modified, or deleted by a shell command (`bash`).
    @discardableResult
    func recordWorkspaceMutation(
        beforeTree: [String: FileSnapshot],
        sessionID: UUID?,
        anchorMessageCount: Int?,
        agentName: String,
        toolName: String = "bash",
        commandPreview: String
    ) -> CheckpointRecord? {
        let afterTree = captureWorkspaceTree()
        let allPaths = Set(beforeTree.keys).union(afterTree.keys).sorted()
        var changes: [CheckpointFileChange] = []
        for absPath in allPaths {
            let before = beforeTree[absPath]
            let after = afterTree[absPath]
            guard before?.sha256 != after?.sha256 else { continue }
            let url = URL(fileURLWithPath: absPath)
            let stats = UnifiedDiff.lineStats(oldData: blobData(for: before), newData: blobData(for: after))
            changes.append(CheckpointFileChange(
                relativePath: displayRelativePath(for: url),
                absolutePath: absPath,
                before: before,
                after: after,
                addedLines: stats.added,
                removedLines: stats.removed
            ))
        }
        guard !changes.isEmpty else { return nil }
        let oneLine = commandPreview
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let label = oneLine.count > 48 ? String(oneLine.prefix(48)) + "…" : oneLine
        let rec = CheckpointRecord(
            id: Self.makeID(),
            createdAt: Date(),
            sessionID: sessionID,
            anchorMessageCount: anchorMessageCount,
            agentName: agentName,
            toolName: toolName,
            title: "\(toolName): \(label)",
            kind: .tool,
            changes: changes
        )
        appendRecord(rec)
        return rec
    }

    /// Creates a user-requested manual workspace snapshot so the workspace can be restored to this exact point later.
    @discardableResult
    func createManualCheckpoint(title rawTitle: String = "", sessionID: UUID? = nil, anchorMessageCount: Int? = nil) -> CheckpointRecord {
        let tree = captureWorkspaceTree()
        let cleanTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let rec = CheckpointRecord(
            id: Self.makeID(),
            createdAt: Date(),
            sessionID: sessionID,
            anchorMessageCount: anchorMessageCount,
            agentName: "user",
            toolName: "manual",
            title: cleanTitle.isEmpty ? "手动检查点（\(tree.count) 个文件）" : cleanTitle,
            kind: .manual,
            changes: [],
            workspaceSnapshot: tree
        )
        appendRecord(rec)
        return rec
    }

    /// Checkpoints belonging to `sessionID` (or all checkpoints in the workspace when `sessionID == nil`), newest first.
    func list(for sessionID: UUID? = nil) -> [CheckpointRecord] {
        let filtered: [CheckpointRecord]
        if let sessionID {
            filtered = checkpoints.filter { $0.sessionID == nil || $0.sessionID == sessionID }
        } else {
            filtered = checkpoints
        }
        return filtered.reversed()
    }

    /// Net file changes accumulated during `sessionID` (comparing each file's earliest pre-edit baseline in that session
    /// against its current live content on disk). Files that were reverted back to their baseline automatically disappear.
    func sessionChanges(for sessionID: UUID?) -> [SessionFileDiffSummary] {
        let relevant = checkpoints.filter { rec in
            guard rec.kind == .tool else { return false }
            if let sessionID { return rec.sessionID == sessionID }
            return true
        }
        guard !relevant.isEmpty else { return [] }

        struct Acc {
            var relativePath: String
            var baseline: FileSnapshot?
            var touchCount: Int
            var lastUpdatedAt: Date
        }
        var byPath: [String: Acc] = [:]
        for rec in relevant {
            for c in rec.changes {
                if var existing = byPath[c.absolutePath] {
                    existing.touchCount += 1
                    if rec.createdAt > existing.lastUpdatedAt { existing.lastUpdatedAt = rec.createdAt }
                    byPath[c.absolutePath] = existing
                } else {
                    byPath[c.absolutePath] = Acc(
                        relativePath: c.relativePath,
                        baseline: c.before,
                        touchCount: 1,
                        lastUpdatedAt: rec.createdAt
                    )
                }
            }
        }

        let fm = FileManager.default
        var summaries: [SessionFileDiffSummary] = []
        for (absPath, acc) in byPath {
            let url = URL(fileURLWithPath: absPath)
            var isDir: ObjCBool = false
            let existsNow = fm.fileExists(atPath: absPath, isDirectory: &isDir) && !isDir.boolValue
            let currentData = existsNow ? (try? Data(contentsOf: url)) : nil
            let currentHash = currentData.map { d in SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

            if acc.baseline == nil && !existsNow { continue }
            if let baseHash = acc.baseline?.sha256, baseHash == currentHash { continue }

            let baseData = blobData(for: acc.baseline)
            let stats = UnifiedDiff.lineStats(oldData: baseData, newData: currentData)
            let kind: FileChangeKind = {
                if acc.baseline == nil && existsNow { return .added }
                if acc.baseline != nil && !existsNow { return .deleted }
                return .modified
            }()
            summaries.append(SessionFileDiffSummary(
                relativePath: acc.relativePath,
                absolutePath: absPath,
                kind: kind,
                baselineSnapshot: acc.baseline,
                addedLines: stats.added,
                removedLines: stats.removed,
                touchCount: acc.touchCount,
                lastUpdatedAt: acc.lastUpdatedAt
            ))
        }
        return summaries.sorted { $0.relativePath < $1.relativePath }
    }

    func diff(for summary: SessionFileDiffSummary) -> FileUnifiedDiff {
        let baseData = blobData(for: summary.baselineSnapshot)
        let currentData = FileManager.default.contents(atPath: summary.absolutePath)
        return UnifiedDiff.compute(path: summary.relativePath, oldData: baseData, newData: currentData)
    }

    func diffs(for checkpoint: CheckpointRecord) -> [FileUnifiedDiff] {
        checkpoint.changes.map { c in
            UnifiedDiff.compute(
                path: c.relativePath,
                oldData: blobData(for: c.before),
                newData: blobData(for: c.after)
            )
        }
    }

    /// Restores files according to `checkpointID`:
    /// - For `.tool` checkpoints: rewinds all files touched from `checkpointID` through the latest checkpoint back to
    ///   their state *prior* to `checkpointID` (creating a 1-click `.autoBackup` safety checkpoint first).
    /// - For `.manual` checkpoints: restores the workspace tree to the exact snapshot captured in `checkpointID`.
    /// - For `.autoBackup` checkpoints: restores the backed-up file states saved before an earlier rollback.
    @discardableResult
    func restore(checkpointID: String, createBackup: Bool = true) throws -> CheckpointRestoreResult {
        guard let idx = checkpoints.firstIndex(where: { $0.id == checkpointID }) else {
            throw ToolError("找不到检查点 \(checkpointID)")
        }
        let target = checkpoints[idx]

        switch target.kind {
        case .manual:
            guard let snapTree = target.workspaceSnapshot else {
                throw ToolError("该手动检查点不包含工作区快照数据")
            }
            let currentTree = captureWorkspaceTree()
            let unionPaths = Set(currentTree.keys).union(snapTree.keys).sorted()
            var targetStates: [String: FileSnapshot?] = [:]
            for p in unionPaths where currentTree[p]?.sha256 != snapTree[p]?.sha256 {
                targetStates[p] = snapTree[p]
            }
            let backupID = createBackup ? saveBackupCheckpoint(forPaths: Array(targetStates.keys), sessionID: target.sessionID, note: "回滚到「\(target.title)」前自动备份") : nil
            let applied = try applyTargetStates(targetStates)
            // Drop tool checkpoints created after the manual snapshot, keeping the manual checkpoint & any safety backup.
            let keepBackup = backupID.flatMap { bid in checkpoints.first { $0.id == bid } }
            checkpoints = Array(checkpoints.prefix(idx + 1))
            if let keepBackup, !checkpoints.contains(where: { $0.id == keepBackup.id }) {
                checkpoints.append(keepBackup)
            }
            pruneAndGC()
            save()
            return CheckpointRestoreResult(restoredFiles: applied.restored, deletedFiles: applied.deleted, backupCheckpointID: backupID, anchorMessageCount: target.anchorMessageCount)

        case .autoBackup:
            // An autoBackup stores pre-rollback live states in `before`.
            var targetStates: [String: FileSnapshot?] = [:]
            for c in target.changes {
                targetStates[c.absolutePath] = c.before
            }
            let applied = try applyTargetStates(targetStates)
            checkpoints.removeAll { $0.id == checkpointID }
            pruneAndGC()
            save()
            return CheckpointRestoreResult(restoredFiles: applied.restored, deletedFiles: applied.deleted, backupCheckpointID: nil, anchorMessageCount: nil)

        case .tool:
            // Collect earliest `before` state for every file touched across checkpoints[idx...] (excluding autoBackups).
            var targetStates: [String: FileSnapshot?] = [:]
            for rec in checkpoints[idx...] where rec.kind == .tool {
                for c in rec.changes where targetStates[c.absolutePath] == nil {
                    targetStates[c.absolutePath] = .some(c.before)
                }
            }
            let backupID = createBackup ? saveBackupCheckpoint(forPaths: Array(targetStates.keys), sessionID: target.sessionID, note: "回滚「\(target.title)」前自动备份") : nil
            let applied = try applyTargetStates(targetStates)
            let preservedBackups = checkpoints[idx...].filter { $0.kind == .autoBackup }
            checkpoints = Array(checkpoints[..<idx]) + preservedBackups
            pruneAndGC()
            save()
            return CheckpointRestoreResult(
                restoredFiles: applied.restored,
                deletedFiles: applied.deleted,
                backupCheckpointID: backupID,
                anchorMessageCount: target.anchorMessageCount
            )
        }
    }

    /// Reverts a single file from the Session Changes view back to its pre-session baseline (with safety backup).
    @discardableResult
    func revertSingleFile(_ item: SessionFileDiffSummary, sessionID: UUID?) throws -> URL {
        _ = saveBackupCheckpoint(forPaths: [item.absolutePath], sessionID: sessionID, note: "还原 \(item.relativePath) 前自动备份")
        _ = try applyTargetStates([item.absolutePath: item.baselineSnapshot])
        pruneAndGC()
        save()
        return URL(fileURLWithPath: item.absolutePath)
    }

    /// Reverts all net modified files in `sessionID` back to their pre-session baseline in one atomic step.
    @discardableResult
    func revertAllSessionFiles(for sessionID: UUID?) throws -> Int {
        let items = sessionChanges(for: sessionID)
        guard !items.isEmpty else { return 0 }
        var targets: [String: FileSnapshot?] = [:]
        for item in items { targets[item.absolutePath] = item.baselineSnapshot }
        _ = saveBackupCheckpoint(forPaths: Array(targets.keys), sessionID: sessionID, note: "全部还原（\(items.count) 个文件）前自动备份")
        _ = try applyTargetStates(targets)
        if let sessionID {
            checkpoints.removeAll { $0.kind == .tool && $0.sessionID == sessionID }
        } else {
            checkpoints.removeAll { $0.kind == .tool }
        }
        pruneAndGC()
        save()
        return items.count
    }

    /// Saves a safety backup checkpoint for `paths` right before a destructive discard/rollback action.
    @discardableResult
    func saveBackupCheckpoint(forPaths paths: [String], sessionID: UUID?, note: String) -> String? {
        var backupChanges: [CheckpointFileChange] = []
        for absPath in paths.sorted() {
            let url = URL(fileURLWithPath: absPath)
            let live = captureFile(url)
            backupChanges.append(CheckpointFileChange(
                relativePath: displayRelativePath(for: url),
                absolutePath: absPath,
                before: live,
                after: nil,
                addedLines: 0,
                removedLines: 0
            ))
        }
        guard !backupChanges.isEmpty else { return nil }
        let rec = CheckpointRecord(
            id: Self.makeID(prefix: "bak"),
            createdAt: Date(),
            sessionID: sessionID,
            anchorMessageCount: nil,
            agentName: "system",
            toolName: "backup",
            title: note,
            kind: .autoBackup,
            changes: backupChanges
        )
        checkpoints.append(rec)
        return rec.id
    }

    // MARK: Private helpers

    private func applyTargetStates(_ targets: [String: FileSnapshot?]) throws -> (restored: [URL], deleted: [URL]) {
        let fm = FileManager.default
        var restored: [URL] = []
        var deleted: [URL] = []
        var touchedURLs: [URL] = []

        // First verify all required blobs exist before mutating disk so rollback never half-applies due to a missing blob.
        for (absPath, maybeSnap) in targets {
            if let snap = maybeSnap, !fm.fileExists(atPath: blobURL(for: snap.sha256).path) {
                throw ToolError("检查点快照数据缺失（\(displayRelativePath(for: URL(fileURLWithPath: absPath)))）")
            }
        }

        for absPath in targets.keys.sorted() {
            let url = URL(fileURLWithPath: absPath)
            let maybeSnap = targets[absPath] ?? nil
            if let snap = maybeSnap {
                let data = try Data(contentsOf: blobURL(for: snap.sha256))
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                let perms: Int = snap.isExecutable ? 0o755 : 0o644
                try? fm.setAttributes([.posixPermissions: perms], ofItemAtPath: url.path)
                hashCache.removeValue(forKey: absPath)
                restored.append(url)
                touchedURLs.append(url)
            } else {
                if fm.fileExists(atPath: url.path) {
                    try fm.removeItem(at: url)
                    deleted.append(url)
                    touchedURLs.append(url)
                }
                hashCache.removeValue(forKey: absPath)
            }
        }
        if !touchedURLs.isEmpty {
            onFilesRestored?(touchedURLs)
        }
        return (restored, deleted)
    }

    private func appendRecord(_ rec: CheckpointRecord) {
        checkpoints.append(rec)
        pruneAndGC()
        save()
    }

    private func pruneAndGC() {
        if checkpoints.count > maxCheckpoints {
            checkpoints.removeFirst(checkpoints.count - maxCheckpoints)
        }
        var referenced = Set<String>()
        for rec in checkpoints {
            for c in rec.changes {
                if let b = c.before?.sha256 { referenced.insert(b) }
                if let a = c.after?.sha256 { referenced.insert(a) }
            }
            if let tree = rec.workspaceSnapshot {
                for snap in tree.values { referenced.insert(snap.sha256) }
            }
        }
        guard let blobs = try? FileManager.default.contentsOfDirectory(at: blobsDir, includingPropertiesForKeys: nil) else { return }
        for file in blobs where !referenced.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func makeID(prefix: String = "cp") -> String {
        "\(prefix)_" + String(format: "%08x", UInt32.random(in: 0...UInt32.max))
    }
}

// MARK: - Git Repository Service

struct GitFileItem: Identifiable, Equatable, Sendable {
    var id: String { "\(staged ? "S" : "U"):\(path)" }
    var path: String
    var origPath: String? = nil
    var statusCode: String // M, A, D, R, ?
    var staged: Bool
    var addedLines: Int = 0
    var removedLines: Int = 0

    var kind: FileChangeKind {
        switch statusCode {
        case "A", "?": return .added
        case "D": return .deleted
        case "R": return .renamed
        default: return .modified
        }
    }

    var badgeLabel: String {
        statusCode == "?" ? "未跟踪" : kind.badgeText
    }
}

struct GitCommitItem: Identifiable, Equatable, Sendable {
    var id: String { hash }
    var hash: String
    var shortHash: String
    var author: String
    var relativeDate: String
    var subject: String
}

struct GitWorkspaceStatus: Equatable, Sendable {
    var isRepo: Bool = false
    var rootPath: String = ""
    var branch: String = ""
    var upstream: String? = nil
    var ahead: Int = 0
    var behind: Int = 0
    var staged: [GitFileItem] = []
    var unstaged: [GitFileItem] = []
    var recentCommits: [GitCommitItem] = []

    var totalChangedCount: Int { staged.count + unstaged.count }
}

struct GitServiceError: Error, LocalizedError, Equatable {
    var message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

enum GitRepositoryService {
    static let gitExecutable = URL(fileURLWithPath: "/usr/bin/git")

    struct CommandOutput: Sendable {
        var stdout: String
        var stderr: String
        var exitCode: Int32
    }

    static func runGit(_ args: [String], in directory: URL, timeout: TimeInterval = 15) async -> CommandOutput {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = gitExecutable
                p.arguments = ["-C", directory.path] + args
                var env = ProcessInfo.processInfo.environment
                env["GIT_TERMINAL_PROMPT"] = "0"
                env["GIT_OPTIONAL_LOCKS"] = "0"
                env["LC_ALL"] = "C.UTF-8"
                p.environment = env

                let outPipe = Pipe()
                let errPipe = Pipe()
                p.standardOutput = outPipe
                p.standardError = errPipe
                p.standardInput = FileHandle.nullDevice

                do {
                    try p.run()
                } catch {
                    cont.resume(returning: CommandOutput(stdout: "", stderr: error.localizedDescription, exitCode: 127))
                    return
                }

                let timer = DispatchSource.makeTimerSource(queue: .global())
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    if p.isRunning { p.terminate() }
                }
                timer.resume()

                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                timer.cancel()

                cont.resume(returning: CommandOutput(
                    stdout: String(decoding: outData, as: UTF8.self),
                    stderr: String(decoding: errData, as: UTF8.self),
                    exitCode: p.terminationStatus
                ))
            }
        }
    }

    static func status(in workspace: URL) async -> GitWorkspaceStatus {
        let top = await runGit(["rev-parse", "--show-toplevel"], in: workspace)
        guard top.exitCode == 0 else { return GitWorkspaceStatus(isRepo: false) }
        let rootPath = top.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let repoURL = URL(fileURLWithPath: rootPath.isEmpty ? workspace.path : rootPath)

        async let porcelainTask = runGit(["-c", "core.quotePath=false", "status", "--porcelain=v1", "-b", "-uall"], in: repoURL)
        async let stagedNumTask = runGit(["-c", "core.quotePath=false", "diff", "--cached", "--numstat"], in: repoURL)
        async let unstagedNumTask = runGit(["-c", "core.quotePath=false", "diff", "--numstat"], in: repoURL)
        async let logTask = runGit(["log", "-n", "12", "--pretty=format:%H%x1f%h%x1f%an%x1f%ar%x1f%s"], in: repoURL)

        let porcelain = await porcelainTask
        let stagedNums = parseNumstat((await stagedNumTask).stdout)
        let unstagedNums = parseNumstat((await unstagedNumTask).stdout)
        let logOut = await logTask

        var status = parsePorcelain(porcelain.stdout, stagedStats: stagedNums, unstagedStats: unstagedNums, repoRoot: repoURL)
        status.isRepo = true
        status.rootPath = repoURL.path
        if logOut.exitCode == 0 {
            status.recentCommits = parseCommits(logOut.stdout)
        }
        return status
    }

    static func diff(for item: GitFileItem, in workspace: URL) async -> FileUnifiedDiff {
        let top = await runGit(["rev-parse", "--show-toplevel"], in: workspace)
        let repoRoot = top.exitCode == 0
            ? URL(fileURLWithPath: top.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            : workspace

        if !item.staged && item.statusCode == "?" {
            let fileURL = repoRoot.appendingPathComponent(item.path)
            let data = try? Data(contentsOf: fileURL)
            return UnifiedDiff.compute(path: item.path, oldData: nil, newData: data)
        }
        var args = ["-c", "core.quotePath=false", "diff", "--no-color", "-U3"]
        if item.staged { args.append("--cached") }
        args += ["--", item.path]
        let out = await runGit(args, in: repoRoot)
        let parsed = UnifiedDiff.parseGitPatch(out.stdout, fallbackPath: item.path, fallbackKind: item.kind)
        return parsed.first ?? FileUnifiedDiff(path: item.path, kind: item.kind)
    }

    static func commitDiff(hash: String, in workspace: URL) async -> [FileUnifiedDiff] {
        let out = await runGit(["-c", "core.quotePath=false", "show", "--no-color", "--format=", "-U3", hash], in: workspace)
        guard out.exitCode == 0 else { return [] }
        return UnifiedDiff.parseGitPatch(out.stdout)
    }

    static func initRepository(in workspace: URL) async -> Result<Void, GitServiceError> {
        let out = await runGit(["init"], in: workspace)
        return out.exitCode == 0 ? .success(()) : .failure(GitServiceError(cleanError(out)))
    }

    static func stage(paths: [String], in workspace: URL) async -> Result<Void, GitServiceError> {
        guard !paths.isEmpty else { return .success(()) }
        let out = await runGit(["add", "--"] + paths, in: workspace)
        return out.exitCode == 0 ? .success(()) : .failure(GitServiceError(cleanError(out)))
    }

    static func stageAll(in workspace: URL) async -> Result<Void, GitServiceError> {
        let out = await runGit(["add", "-A"], in: workspace)
        return out.exitCode == 0 ? .success(()) : .failure(GitServiceError(cleanError(out)))
    }

    static func unstage(paths: [String], in workspace: URL) async -> Result<Void, GitServiceError> {
        guard !paths.isEmpty else { return .success(()) }
        let head = await runGit(["rev-parse", "--verify", "HEAD"], in: workspace)
        let args = head.exitCode == 0 ? (["reset", "HEAD", "--"] + paths) : (["rm", "--cached", "-r", "--"] + paths)
        let out = await runGit(args, in: workspace)
        return out.exitCode == 0 ? .success(()) : .failure(GitServiceError(cleanError(out)))
    }

    static func unstageAll(in workspace: URL) async -> Result<Void, GitServiceError> {
        let head = await runGit(["rev-parse", "--verify", "HEAD"], in: workspace)
        let args = head.exitCode == 0 ? ["reset", "HEAD"] : ["rm", "--cached", "-r", "."]
        let out = await runGit(args, in: workspace)
        return out.exitCode == 0 ? .success(()) : .failure(GitServiceError(cleanError(out)))
    }

    @MainActor
    static func discard(item: GitFileItem, in workspace: URL, checkpointStore: CheckpointStore?, sessionID: UUID? = nil) async -> Result<Void, GitServiceError> {
        let top = await runGit(["rev-parse", "--show-toplevel"], in: workspace)
        let repoRoot = top.exitCode == 0
            ? URL(fileURLWithPath: top.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            : workspace
        let fileURL = repoRoot.appendingPathComponent(item.path).standardizedFileURL
        _ = checkpointStore?.saveBackupCheckpoint(
            forPaths: [fileURL.path],
            sessionID: sessionID,
            note: "Git 放弃改动（\(item.path)）前自动备份"
        )
        checkpointStore?.save()

        if item.statusCode == "?" {
            do {
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    try FileManager.default.removeItem(at: fileURL)
                }
                checkpointStore?.onFilesRestored?([fileURL])
                return .success(())
            } catch {
                return .failure(GitServiceError(error.localizedDescription))
            }
        }
        let out = await runGit(["checkout", "--", item.path], in: repoRoot)
        if out.exitCode == 0 {
            checkpointStore?.onFilesRestored?([fileURL])
            return .success(())
        }
        return .failure(GitServiceError(cleanError(out)))
    }

    static func commit(message rawMessage: String, stageAllIfEmpty: Bool, in workspace: URL) async -> Result<String, GitServiceError> {
        let message = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return .failure(GitServiceError("请填写提交说明（Commit Message）")) }

        if stageAllIfEmpty {
            let stagedCheck = await runGit(["diff", "--cached", "--name-only"], in: workspace)
            if stagedCheck.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if case .failure(let err) = await stageAll(in: workspace) { return .failure(err) }
            }
        }

        // Ensure git author identity exists (fallback to local HarnessStudio author only if user.name/email are unset).
        let nameCheck = await runGit(["config", "user.name"], in: workspace)
        let emailCheck = await runGit(["config", "user.email"], in: workspace)
        var commitArgs: [String] = []
        if nameCheck.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            commitArgs += ["-c", "user.name=\(NSFullUserName().isEmpty ? "HarnessStudio" : NSFullUserName())"]
        }
        if emailCheck.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            commitArgs += ["-c", "user.email=\(NSUserName())@localhost"]
        }
        commitArgs += ["commit", "-m", message]

        let out = await runGit(commitArgs, in: workspace)
        guard out.exitCode == 0 else { return .failure(GitServiceError(cleanError(out))) }
        let firstLine = out.stdout.components(separatedBy: "\n").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "提交成功"
        return .success(firstLine)
    }

    static func pull(in workspace: URL) async -> Result<String, GitServiceError> {
        let out = await runGit(["pull", "--ff-only"], in: workspace, timeout: 60)
        return out.exitCode == 0
            ? .success(out.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            : .failure(GitServiceError(cleanError(out)))
    }

    static func push(in workspace: URL) async -> Result<String, GitServiceError> {
        let out = await runGit(["push"], in: workspace, timeout: 60)
        return out.exitCode == 0
            ? .success([out.stdout, out.stderr].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
            : .failure(GitServiceError(cleanError(out)))
    }

    // MARK: Parsing helpers

    private static func cleanError(_ out: CommandOutput) -> String {
        let combined = (out.stderr.isEmpty ? out.stdout : out.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
        return combined.isEmpty ? "git 命令执行失败（退出码 \(out.exitCode)）" : combined
    }

    private static func parseNumstat(_ text: String) -> [String: (Int, Int)] {
        var map: [String: (Int, Int)] = [:]
        for line in text.components(separatedBy: "\n") where !line.isEmpty {
            let cols = line.split(separator: "\t", maxSplits: 2).map(String.init)
            guard cols.count == 3 else { continue }
            let a = Int(cols[0]) ?? 0
            let r = Int(cols[1]) ?? 0
            var path = cols[2]
            if let arrow = path.range(of: " => ") {
                path = String(path[arrow.upperBound...]).replacingOccurrences(of: "}", with: "")
            }
            map[path] = (a, r)
        }
        return map
    }

    private static func parsePorcelain(
        _ text: String,
        stagedStats: [String: (Int, Int)],
        unstagedStats: [String: (Int, Int)],
        repoRoot: URL
    ) -> GitWorkspaceStatus {
        var st = GitWorkspaceStatus()
        for line in text.components(separatedBy: "\n") where !line.isEmpty {
            if line.hasPrefix("## ") {
                let header = String(line.dropFirst(3))
                var branchPart = header
                if let bracketStart = header.range(of: " [") {
                    branchPart = String(header[..<bracketStart.lowerBound])
                    let meta = header[bracketStart.upperBound...].replacingOccurrences(of: "]", with: "")
                    for piece in meta.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                        if piece.hasPrefix("ahead "), let v = Int(piece.dropFirst(6)) { st.ahead = v }
                        if piece.hasPrefix("behind "), let v = Int(piece.dropFirst(7)) { st.behind = v }
                    }
                }
                if let dots = branchPart.range(of: "...") {
                    st.branch = String(branchPart[..<dots.lowerBound])
                    st.upstream = String(branchPart[dots.upperBound...])
                } else if branchPart.hasPrefix("No commits yet on ") {
                    st.branch = String(branchPart.dropFirst("No commits yet on ".count))
                } else {
                    st.branch = branchPart
                }
                continue
            }
            guard line.count >= 3 else { continue }
            let chars = Array(line)
            let x = String(chars[0])
            let y = String(chars[1])
            let rawPath = String(chars.dropFirst(3))
            var path = rawPath
            var origPath: String? = nil
            if let arrow = rawPath.range(of: " -> ") {
                origPath = String(rawPath[..<arrow.lowerBound])
                path = String(rawPath[arrow.upperBound...])
            }

            if x == "?" && y == "?" {
                // Hide HarnessStudio's internal dot-directories from cluttering untracked review if unignored.
                let firstComp = path.split(separator: "/").first.map(String.init) ?? path
                if CheckpointStore.skippedDirectories.contains(firstComp) || firstComp == ".scheduled_tasks.json" {
                    continue
                }
                let fileURL = repoRoot.appendingPathComponent(path)
                let lineCount: Int = {
                    guard let data = try? Data(contentsOf: fileURL), data.count <= 500_000, !UnifiedDiff.isBinaryData(data) else { return 0 }
                    return UnifiedDiff.splitLines(data).count
                }()
                st.unstaged.append(GitFileItem(path: path, statusCode: "?", staged: false, addedLines: lineCount, removedLines: 0))
                continue
            }

            if x != " " && x != "?" {
                let s = stagedStats[path] ?? (0, 0)
                st.staged.append(GitFileItem(path: path, origPath: origPath, statusCode: x, staged: true, addedLines: s.0, removedLines: s.1))
            }
            if y != " " && y != "?" {
                let u = unstagedStats[path] ?? (0, 0)
                st.unstaged.append(GitFileItem(path: path, origPath: origPath, statusCode: y, staged: false, addedLines: u.0, removedLines: u.1))
            }
        }
        return st
    }

    private static func parseCommits(_ text: String) -> [GitCommitItem] {
        text.components(separatedBy: "\n").compactMap { line -> GitCommitItem? in
            let parts = line.components(separatedBy: "\u{1f}")
            guard parts.count >= 5 else { return nil }
            return GitCommitItem(
                hash: parts[0],
                shortHash: parts[1],
                author: parts[2],
                relativeDate: parts[3],
                subject: parts[4]
            )
        }
    }
}
