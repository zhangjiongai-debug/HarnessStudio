import Foundation

/// User-facing data locations. The project folder name is unchanged;
/// only the installed app and its support/workspace paths were renamed.
enum AppPaths {
    static let appName = "HarnessStudio"
    /// Older folder names, tried in order when the current support dir has no config yet.
    static let legacySupportNames = ["Harness Studio", "Agent Studio"]
    static let workspaceFolder = "HarnessStudio"
    static let workspacesContainer = "workspaces"
    static let defaultWorkspaceName = "default"

    static var workspacesRoot: URL { workspacesRoot(home: FileManager.default.homeDirectoryForCurrentUser) }

    static func workspacesRoot(home: URL) -> URL {
        home.appendingPathComponent("\(workspaceFolder)/\(workspacesContainer)", isDirectory: true)
    }

    static var defaultWorkspace: URL { defaultWorkspace(home: FileManager.default.homeDirectoryForCurrentUser) }

    static func defaultWorkspace(home: URL) -> URL {
        workspacesRoot(home: home).appendingPathComponent(defaultWorkspaceName, isDirectory: true)
    }

    /// Single-workspace folder used by versions <= 1.0.15: a sibling `workspace/` next to `workspaces/`.
    static func legacySingleWorkspace(workspacesRoot: URL) -> URL {
        workspacesRoot.standardizedFileURL.deletingLastPathComponent().appendingPathComponent("workspace", isDirectory: true)
    }

    /// Moves `<root>/../workspace` to `<root>/default` once. Stored path references are remapped after decoding
    /// (see `remapLegacyWorkspace`), because JSON files escape `/` and are not safe to rewrite as text.
    @discardableResult
    static func migrateLegacyWorkspaceIfNeeded(workspacesRoot root: URL) -> Bool {
        let fm = FileManager.default
        let legacy = legacySingleWorkspace(workspacesRoot: root)
        let dest = root.standardizedFileURL.appendingPathComponent(defaultWorkspaceName, isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: legacy.path, isDirectory: &isDir), isDir.boolValue,
              !fm.fileExists(atPath: dest.path) else { return false }
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try fm.moveItem(at: legacy, to: dest)
            return true
        } catch {
            return false
        }
    }

    /// Maps the old single-workspace path (and anything inside it) to its new location under `<root>/default`.
    static func remapLegacyWorkspace(_ path: String, workspacesRoot root: URL) -> String {
        let legacy = legacySingleWorkspace(workspacesRoot: root).path
        let dest = root.standardizedFileURL.appendingPathComponent(defaultWorkspaceName, isDirectory: true).path
        let p = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
        if p == legacy { return dest }
        if p.hasPrefix(legacy + "/") { return dest + p.dropFirst(legacy.count) }
        return path
    }

    static var defaultSupportDir: URL {
        defaultSupportDir(appSupportRoot: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
    }

    static func defaultSupportDir(appSupportRoot: URL) -> URL {
        appSupportRoot.appendingPathComponent(appName, isDirectory: true)
    }

    static func legacySupportDirs(appSupportRoot: URL) -> [URL] {
        legacySupportNames.map { appSupportRoot.appendingPathComponent($0, isDirectory: true) }
    }

    /// Copies an older Application Support folder into the current one when the
    /// current folder has no `config.json` yet. Known older names: "Harness Studio", "Agent Studio".
    /// The source folder is left in place. Returns true if anything was copied.
    @discardableResult
    static func migrateLegacySupportIfNeeded(legacy: URL? = nil, dest: URL? = nil) -> Bool {
        let fm = FileManager.default
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dst = dest ?? defaultSupportDir(appSupportRoot: root)
        if fm.fileExists(atPath: dst.appendingPathComponent("config.json").path) { return false }
        let sources: [URL]
        if let legacy {
            sources = [legacy]
        } else {
            sources = legacySupportDirs(appSupportRoot: root)
        }
        for src in sources {
            if copySupport(from: src, to: dst) { return true }
        }
        return false
    }

    private static func copySupport(from src: URL, to dst: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: src.path, isDirectory: &isDir), isDir.boolValue else { return false }
        if fm.fileExists(atPath: dst.appendingPathComponent("config.json").path) { return false }
        do {
            if !fm.fileExists(atPath: dst.path) {
                try fm.copyItem(at: src, to: dst)
                return true
            }
            var copied = false
            let items = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            for item in items {
                let target = dst.appendingPathComponent(item.lastPathComponent)
                if !fm.fileExists(atPath: target.path) {
                    try fm.copyItem(at: item, to: target)
                    copied = true
                }
            }
            return copied
        } catch {
            return false
        }
    }
}

enum WorkspaceNameError: LocalizedError, Equatable {
    case empty
    case tooLong
    case invalidCharacters
    case alreadyExists(String)

    var errorDescription: String? {
        switch self {
        case .empty: return "请输入工作区名称"
        case .tooLong: return "工作区名称不能超过 64 个字符"
        case .invalidCharacters: return "名称不能包含 /、\\、: 或以 . 开头"
        case .alreadyExists(let name): return "工作区「\(name)」已存在"
        }
    }
}

/// Pure normalization, discovery, and creation helpers for managed workspaces under `workspaces/`.
enum WorkspaceRegistry {
    static func normalize(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = trimmed.isEmpty ? AppPaths.defaultWorkspace.path : (trimmed as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    static func sanitize(workspaces: [String], active: String) -> (workspaces: [String], active: String) {
        let normActive = normalize(active)
        var seen: Set<String> = []
        var ordered: [String] = []
        for raw in workspaces {
            let n = normalize(raw)
            if seen.insert(n).inserted { ordered.append(n) }
        }
        if seen.insert(normActive).inserted {
            ordered.append(normActive)
        }
        return (ordered, normActive)
    }

    /// Scans `root` (`~/HarnessStudio/workspaces/`) for workspace subdirectories, always placing `default` first.
    static func discover(in root: URL, ensureDefault: Bool = true) -> [String] {
        let fm = FileManager.default
        let stdRoot = root.standardizedFileURL
        try? fm.createDirectory(at: stdRoot, withIntermediateDirectories: true)
        let defaultURL = stdRoot.appendingPathComponent(AppPaths.defaultWorkspaceName, isDirectory: true).standardizedFileURL
        if ensureDefault {
            try? fm.createDirectory(at: defaultURL, withIntermediateDirectories: true)
        }
        let entries = (try? fm.contentsOfDirectory(at: stdRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        var dirs: [URL] = []
        for url in entries {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                dirs.append(url.standardizedFileURL)
            }
        }
        dirs.sort { a, b in
            let an = a.lastPathComponent
            let bn = b.lastPathComponent
            if an == AppPaths.defaultWorkspaceName && bn != AppPaths.defaultWorkspaceName { return true }
            if bn == AppPaths.defaultWorkspaceName && an != AppPaths.defaultWorkspaceName { return false }
            return an.localizedStandardCompare(bn) == .orderedAscending
        }
        return dirs.map(\.path)
    }

    static func validateNewName(_ raw: String, in root: URL) throws -> (name: String, url: URL) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw WorkspaceNameError.empty }
        guard name.count <= 64 else { throw WorkspaceNameError.tooLong }
        if name.hasPrefix(".") || name == ".." || name.contains("/") || name.contains("\\") || name.contains(":") || name.contains("\0") || name.contains("\n") || name.contains("\r") {
            throw WorkspaceNameError.invalidCharacters
        }
        let stdRoot = root.standardizedFileURL
        let existing = (try? FileManager.default.contentsOfDirectory(at: stdRoot, includingPropertiesForKeys: nil, options: [])) ?? []
        if existing.contains(where: { $0.lastPathComponent.lowercased() == name.lowercased() }) {
            throw WorkspaceNameError.alreadyExists(name)
        }
        let url = stdRoot.appendingPathComponent(name, isDirectory: true).standardizedFileURL
        return (name, url)
    }

    @discardableResult
    static func create(named raw: String, in root: URL) throws -> URL {
        let (_, url) = try validateNewName(raw, in: root)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func removing(_ path: String, from workspaces: [String], active: String) -> (workspaces: [String], active: String)? {
        let target = normalize(path)
        let clean = sanitize(workspaces: workspaces, active: active)
        let remaining = clean.workspaces.filter { $0 != target }
        guard let first = remaining.first else { return nil }
        let nextActive = clean.active == target ? first : clean.active
        return (remaining, nextActive)
    }

    static func isManaged(_ path: String, in workspacesRoot: URL) -> Bool {
        let norm = normalize(path)
        let stdRoot = normalize(workspacesRoot.path)
        return PathTools.isInside(URL(fileURLWithPath: norm), root: URL(fileURLWithPath: stdRoot)) && norm != stdRoot
    }

    /// Combines discovered managed workspaces under `workspacesRoot` (`default` first, then alphabetical)
    /// with any registered external repository directories that still exist on disk.
    static func mergeManagedAndExternal(managed: [String], configured: [String], workspacesRoot: URL) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for m in managed {
            let norm = normalize(m)
            if seen.insert(norm).inserted { result.append(norm) }
        }
        let fm = FileManager.default
        for raw in configured {
            let norm = normalize(raw)
            guard !seen.contains(norm), !isManaged(norm, in: workspacesRoot), norm != normalize(workspacesRoot.path) else { continue }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: norm, isDirectory: &isDir), isDir.boolValue {
                seen.insert(norm)
                result.append(norm)
            }
        }
        return result
    }

    static func hasDurableCrons(at workspacePath: String) -> Bool {
        let url = URL(fileURLWithPath: normalize(workspacePath)).appendingPathComponent(".scheduled_tasks.json")
        guard let data = try? Data(contentsOf: url) else { return false }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        let jobs = (try? d.decode([CronJob].self, from: data)) ?? []
        return !jobs.isEmpty
    }
}
