import Foundation

/// Validation and disk I/O for SKILL.md files edited inside the app.
enum SkillDocument {
    static func template(name: String, description: String = "一句话说明何时使用这个技能") -> String {
        let safe = (try? validatedName(name)) ?? name
        return "---\nname: \(safe)\ndescription: \(description)\n---\n\n# \(safe)\n\n在这里写详细步骤。\n"
    }

    /// Accepts English letters, digits, hyphen and underscore; must start with a letter.
    static func validatedName(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { throw SkillDocumentError.invalidName("请填写技能名") }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        guard name.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              let first = name.unicodeScalars.first,
              CharacterSet.letters.contains(first) else {
            throw SkillDocumentError.invalidName("技能名只能用英文字母、数字、连字符和下划线，并以字母开头")
        }
        return name
    }

    /// Returns a Chinese error message, or `nil` if the document is valid.
    static func validateMarkdown(_ text: String) -> String? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "内容不能为空"
        }
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else {
            return "缺少 YAML 头（文件需以 --- 开头）"
        }
        guard lines.dropFirst().contains(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else {
            return "YAML 头没有结束的 ---"
        }
        let (meta, _) = Frontmatter.parse(text)
        let name = (meta["name"] ?? "").trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return "头信息里需要 name 字段" }
        do { _ = try validatedName(name) } catch {
            return "头信息里的 name 无效：\(error.localizedDescription)"
        }
        let desc = (meta["description"] ?? "").trimmingCharacters(in: .whitespaces)
        if desc.isEmpty { return "头信息里需要 description 字段（一句话说明何时使用）" }
        return nil
    }

    static func fileURL(workspace: URL, name: String) -> URL {
        workspace.appendingPathComponent("skills/\(name)/SKILL.md")
    }

    /// Writes `text` to `file`. When `overwrite` is false, fails if the file already exists.
    static func save(_ text: String, to file: URL, overwrite: Bool) throws {
        if let err = validateMarkdown(text) { throw SkillDocumentError.invalidDocument(err) }
        let fm = FileManager.default
        if !overwrite, fm.fileExists(atPath: file.path) {
            throw SkillDocumentError.alreadyExists
        }
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }
}

enum SkillDocumentError: LocalizedError, Equatable {
    case invalidName(String)
    case invalidDocument(String)
    case alreadyExists
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidName(let m), .invalidDocument(let m), .writeFailed(let m): return m
        case .alreadyExists: return "已有同名技能，请改名或直接编辑已有技能"
        }
    }
}
