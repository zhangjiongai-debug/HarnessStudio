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
