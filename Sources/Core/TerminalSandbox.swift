import Darwin
import Foundation

/// Configuration for the macOS Seatbelt (`sandbox-exec`) terminal sandbox, modeled after Antigravity's
/// Standard Sandbox Mode:
/// - Full read/write access to the active workspace, agent `cwd` (e.g. git worktrees), `/tmp`, and explicit user allowlists.
/// - Read access to system binaries/libraries while blocking sensitive credential stores (`~/.ssh`, `~/.aws`, `~/.gnupg`, Keychains).
/// - No network access by default unless `allowNetwork` is enabled or the command runs with `bypass_sandbox=true` after approval.
struct SandboxConfig: Equatable, Sendable {
    var enabled: Bool = true
    var allowNetwork: Bool = false
    var workspace: URL
    var cwd: URL
    var extraWritablePaths: [String] = []
    var protectedWritePaths: [String] = []
    var homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser

    init(
        enabled: Bool = true,
        allowNetwork: Bool = false,
        workspace: URL,
        cwd: URL? = nil,
        extraWritablePaths: [String] = [],
        protectedWritePaths: [String] = [],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.enabled = enabled
        self.allowNetwork = allowNetwork
        self.workspace = workspace.standardizedFileURL
        self.cwd = (cwd ?? workspace).standardizedFileURL
        self.extraWritablePaths = extraWritablePaths
        self.protectedWritePaths = protectedWritePaths
        self.homeDirectory = homeDirectory.standardizedFileURL
    }
}

enum TerminalSandbox {
    static let sandboxExecPath = "/usr/bin/sandbox-exec"

    /// Returns `true` when the current process is already confined by an outer macOS Seatbelt profile
    /// (for example inside a sandboxed CI or agent runner), where nested `sandbox_apply` is disallowed by XNU.
    static var isProcessAlreadySandboxed: Bool {
        typealias SandboxCheckFn = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = dlsym(rtldDefault, "sandbox_check") else { return false }
        let fn = unsafeBitCast(sym, to: SandboxCheckFn.self)
        return fn(Darwin.getpid(), nil, 0) != 0
    }

    static var isSandboxExecAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: sandboxExecPath)
    }

    /// True when `HarnessStudio` can wrap child shell processes in `/usr/bin/sandbox-exec`.
    static var canApplySeatbelt: Bool {
        isSandboxExecAvailable && !isProcessAlreadySandboxed
    }

    /// Escapes a filesystem path for embedding inside a Seatbelt Scheme `(subpath "...")` or `(literal "...")` string.
    static func escapeSBPL(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Lexically collapses `.`, `..`, and duplicate slashes without calling `NSString.standardizingPath`
    /// (which strips leading `/private` on macOS and would break Seatbelt kernel vnode path matching).
    private static func lexicalNormalize(_ rawPath: String) -> String {
        let absPath: String
        if rawPath.hasPrefix("/") {
            absPath = rawPath
        } else {
            let cwd = FileManager.default.currentDirectoryPath
            absPath = cwd.hasSuffix("/") ? (cwd + rawPath) : (cwd + "/" + rawPath)
        }
        var stack: [Substring] = []
        for part in absPath.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !stack.isEmpty { stack.removeLast() }
            } else {
                stack.append(part)
            }
        }
        return stack.isEmpty ? "/" : "/" + stack.joined(separator: "/")
    }

    /// Resolves symlinks/firmlinks via POSIX `realpath(3)` (preserving `/private/tmp` and `/private/var/...`
    /// unlike Foundation's `URL.resolvingSymlinksInPath()`). When leaf components do not exist yet on disk
    /// (e.g. `<workspace>/.git/hooks`), resolves the deepest existing ancestor and re-appends the suffix.
    private static func posixResolvePath(_ normalizedPath: String) -> String? {
        if let ptr = Darwin.realpath(normalizedPath, nil) {
            defer { Darwin.free(ptr) }
            return String(cString: ptr)
        }
        let parts = normalizedPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty else { return nil }
        for splitIdx in Swift.stride(from: parts.count - 1, through: 1, by: -1) {
            let ancestor = "/" + parts[0..<splitIdx].joined(separator: "/")
            if let ptr = Darwin.realpath(ancestor, nil) {
                defer { Darwin.free(ptr) }
                let resolvedAncestor = String(cString: ptr)
                let suffix = parts[splitIdx..<parts.count].joined(separator: "/")
                return resolvedAncestor == "/" ? "/\(suffix)" : "\(resolvedAncestor)/\(suffix)"
            }
        }
        return nil
    }

    /// Pairs macOS root symlinks (`/tmp`, `/var`, `/etc`) with their canonical `/private/*` vnode paths.
    private static func privateSymlinkVariants(_ path: String) -> [String] {
        var out = [path]
        for root in ["/tmp", "/var", "/etc"] {
            let priv = "/private" + root
            if path == root || path.hasPrefix(root + "/") {
                out.append("/private" + path)
            } else if path == priv || path.hasPrefix(priv + "/") {
                out.append(String(path.dropFirst("/private".count)))
            }
        }
        return out
    }

    /// Expands a list of paths into deduplicated lexical, standardized, and POSIX `realpath`-resolved paths so
    /// macOS root symlinks (`/tmp` → `/private/tmp`, `/var` → `/private/var`) always match in Seatbelt kernel hooks.
    static func expandedPaths(_ rawPaths: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for item in rawPaths {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let tildeExpanded: String
            if trimmed == "~" {
                tildeExpanded = home
            } else if trimmed.hasPrefix("~/") {
                tildeExpanded = home + String(trimmed.dropFirst(1))
            } else {
                tildeExpanded = (trimmed as NSString).expandingTildeInPath
            }
            let lexical = lexicalNormalize(tildeExpanded)
            let standardized = URL(fileURLWithPath: lexical).standardizedFileURL.path
            var bases = [lexical, standardized]
            if let real = posixResolvePath(lexical) {
                bases.append(real)
            }
            for base in bases {
                for candidate in privateSymlinkVariants(base) where !candidate.isEmpty && candidate != "/" {
                    if seen.insert(candidate).inserted {
                        result.append(candidate)
                    }
                }
            }
        }
        return result
    }

    /// Generates a macOS Seatbelt (`sandbox-exec`) SBPL profile implementing Antigravity's Standard Sandbox Mode.
    static func generateProfile(_ config: SandboxConfig) -> String {
        let writableRoots = expandedPaths([
            "/tmp",
            "/private/tmp",
            "/var/folders",
            "/private/var/folders",
            NSTemporaryDirectory(),
            config.workspace.path,
            config.cwd.path,
        ] + config.extraWritablePaths)

        let home = config.homeDirectory.path
        let sensitiveSubpaths = expandedPaths([
            "\(home)/.ssh",
            "\(home)/.gnupg",
            "\(home)/.aws",
            "\(home)/.kube",
            "\(home)/.config/gh",
            "\(home)/Library/Keychains",
        ])
        let sensitiveLiterals = expandedPaths([
            "\(home)/.netrc",
            "\(home)/.npmrc",
            "\(home)/.pypirc",
        ])

        // Protect security-critical paths from writes even if they fall under an allowed root:
        // credential dirs, HarnessStudio's own support dir (hooks.json / config.json), and .git/hooks.
        let hardProtectedWrites = expandedPaths(
            sensitiveSubpaths +
            config.protectedWritePaths + [
                config.workspace.appendingPathComponent(".git/hooks").path,
                config.cwd.appendingPathComponent(".git/hooks").path,
            ]
        )

        var lines: [String] = [
            "(version 1)",
            "(allow default)",
        ]

        // 1. Network policy: Standard Sandbox Mode blocks IP networking and external UNIX sockets.
        if !config.allowNetwork {
            lines.append("(deny network*)")
            lines.append("(allow network-outbound (literal \"/private/var/run/syslog\") (literal \"/var/run/syslog\"))")
            let localUnixRoots = expandedPaths([
                "/tmp",
                "/private/tmp",
                "/var/folders",
                "/private/var/folders",
                config.workspace.path,
                config.cwd.path,
            ])
            if !localUnixRoots.isEmpty {
                let filters = localUnixRoots.map { "(subpath \"\(escapeSBPL($0))\")" }.joined(separator: " ")
                lines.append("(allow network-outbound \(filters))")
                lines.append("(allow network-bind \(filters))")
            }
        }

        // 2. Filesystem write policy: deny all writes globally, then allow workspace, cwd, temp, and standard /dev nodes.
        lines.append("(deny file-write*)")
        var allowWriteClauses: [String] = [
            "(literal \"/dev/null\")",
            "(literal \"/dev/zero\")",
            "(literal \"/dev/random\")",
            "(literal \"/dev/urandom\")",
            "(literal \"/dev/tty\")",
            "(literal \"/dev/ptmx\")",
            "(literal \"/dev/dtracehelper\")",
            "(subpath \"/dev/fd\")",
            "(regex #\"^/dev/ttys[0-9]+$\")",
        ]
        for path in writableRoots {
            allowWriteClauses.append("(subpath \"\(escapeSBPL(path))\")")
        }
        lines.append("(allow file-write*\n  " + allowWriteClauses.joined(separator: "\n  ") + ")")

        if !hardProtectedWrites.isEmpty {
            let denyWriteClauses = hardProtectedWrites.map { "(subpath \"\(escapeSBPL($0))\")" }.joined(separator: "\n  ")
            lines.append("(deny file-write*\n  \(denyWriteClauses))")
        }
        if !sensitiveLiterals.isEmpty {
            let denyLiteralWrites = sensitiveLiterals.map { "(literal \"\(escapeSBPL($0))\")" }.joined(separator: "\n  ")
            lines.append("(deny file-write*\n  \(denyLiteralWrites))")
        }

        // 3. Credential read protection: block reading contents / directory listings of sensitive user secrets
        //    (unless the workspace itself was explicitly placed inside one, which never happens in normal usage).
        let wsExpanded = Set(expandedPaths([config.workspace.path, config.cwd.path]))
        let guardedReadSubpaths = sensitiveSubpaths.filter { secret in
            !wsExpanded.contains { ws in ws == secret || ws.hasPrefix(secret + "/") }
        }
        var denyReadClauses: [String] = guardedReadSubpaths.map { "(subpath \"\(escapeSBPL($0))\")" }
        denyReadClauses += sensitiveLiterals.map { "(literal \"\(escapeSBPL($0))\")" }
        if !denyReadClauses.isEmpty {
            lines.append("(deny file-read-data\n  " + denyReadClauses.joined(separator: "\n  ") + ")")
        }

        return lines.joined(separator: "\n")
    }

    /// Compiles an SBPL profile string via macOS `libsandbox.1.dylib` (`sandbox_compile_string`) without
    /// mutating the current process. Returns `nil` when valid, or the compiler error string when invalid.
    static func validateProfile(_ profile: String) -> String? {
        guard let handle = dlopen("/usr/lib/libsandbox.1.dylib", RTLD_NOW) else { return nil }
        typealias CompileFn = @convention(c) (
            UnsafePointer<CChar>,
            UnsafeMutableRawPointer?,
            UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
        ) -> UnsafeMutableRawPointer?
        typealias FreeProfileFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
        guard let compileSym = dlsym(handle, "sandbox_compile_string"),
              let freeSym = dlsym(handle, "sandbox_free_profile") else {
            return nil
        }
        let compile = unsafeBitCast(compileSym, to: CompileFn.self)
        let freeProfile = unsafeBitCast(freeSym, to: FreeProfileFn.self)
        var errPtr: UnsafeMutablePointer<CChar>? = nil
        let compiled = profile.withCString { cStr in
            compile(cStr, nil, &errPtr)
        }
        if let compiled {
            freeProfile(compiled)
            return nil
        }
        if let errPtr {
            let message = String(cString: errPtr)
            Darwin.free(errPtr)
            return message
        }
        return "unknown sandbox_compile_string error"
    }

    /// Resolves the executable and arguments used to launch a shell command.
    static func invocation(command: String, config: SandboxConfig?) -> (executable: URL, arguments: [String], sandboxed: Bool) {
        if let config, config.enabled, canApplySeatbelt {
            let profile = generateProfile(config)
            if validateProfile(profile) == nil {
                return (
                    URL(fileURLWithPath: sandboxExecPath),
                    ["-p", profile, "/bin/zsh", "-lc", command],
                    true
                )
            }
        }
        return (URL(fileURLWithPath: "/bin/zsh"), ["-lc", command], false)
    }

    /// Detects whether a failed sandboxed command likely hit a Seatbelt file-write or network restriction
    /// so `bash` can append a concise hint guiding the agent to retry with `bypass_sandbox=true` if appropriate.
    static func looksLikeSandboxViolation(output: String, exitCode: Int32?) -> Bool {
        guard let code = exitCode, code != 0 else { return false }
        let lower = output.lowercased()
        let signals = [
            "operation not permitted",
            "read-only file system",
            "network is unreachable",
            "nodename nor servname provided",
            "could not resolve host",
            "failed to connect to",
            "temporary failure in name resolution",
            "permission denied",
        ]
        return signals.contains { lower.contains($0) }
    }
}
