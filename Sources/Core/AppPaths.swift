import Foundation

/// User-facing data locations. The project folder name is unchanged;
/// only the installed app and its support/workspace paths were renamed.
enum AppPaths {
    static let appName = "HarnessStudio"
    /// Older folder names, tried in order when the current support dir has no config yet.
    static let legacySupportNames = ["Harness Studio", "Agent Studio"]
    static let workspaceFolder = "HarnessStudio"

    static var defaultWorkspace: URL { defaultWorkspace(home: FileManager.default.homeDirectoryForCurrentUser) }

    static func defaultWorkspace(home: URL) -> URL {
        home.appendingPathComponent("\(workspaceFolder)/workspace")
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

/// Pure normalization and persistence helpers for multi-workspace management.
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

    static func removing(_ path: String, from workspaces: [String], active: String) -> (workspaces: [String], active: String)? {
        let target = normalize(path)
        let clean = sanitize(workspaces: workspaces, active: active)
        let remaining = clean.workspaces.filter { $0 != target }
        guard let first = remaining.first else { return nil }
        let nextActive = clean.active == target ? first : clean.active
        return (remaining, nextActive)
    }

    static func hasDurableCrons(at workspacePath: String) -> Bool {
        let url = URL(fileURLWithPath: normalize(workspacePath)).appendingPathComponent(".scheduled_tasks.json")
        guard let data = try? Data(contentsOf: url) else { return false }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        let jobs = (try? d.decode([CronJob].self, from: data)) ?? []
        return !jobs.isEmpty
    }
}
