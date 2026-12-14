import Foundation

/// Voice transcription over DashScope's multimodal-generation endpoint (Foundation only, so the
/// request builder and parser are covered by the Core tests).
enum VoiceASR {
    /// ASR model used for voice input. Change it here.
    static let model = "qwen-audio-3.1-asr-flash"
    static let path = "/api/v1/services/aigc/multimodal-generation/generation"
    /// Native disfluency removal (drops fillers and self-corrections).
    static let disfluencyRemoval = true
    /// DashScope limits: at most 400 characters per context turn.
    static let maxContextCharactersPerMessage = 400
    static let maxContextMessages = 5
    /// Recordings whose peak sample is below this (of 32767) are treated as silence.
    static let silencePeak = 32

    static func endpoint(host: String) -> URL? { URL(string: "https://\(host)\(path)") }

    // MARK: Request

    static func requestBody(audio: Data, context: [String] = [], model: String = VoiceASR.model,
                            disfluencyRemoval: Bool = VoiceASR.disfluencyRemoval) throws -> Data {
        var messages: [[String: Any]] = context.prefix(maxContextMessages).map {
            ["role": "user", "content": [["type": "input_text", "text": String($0.prefix(maxContextCharactersPerMessage))]]]
        }
        messages.append(["role": "user", "content": [[
            "type": "input_audio",
            "input_audio": ["data": "data:audio/wav;base64," + audio.base64EncodedString()],
        ]]])
        var parameters: [String: Any] = ["format": "wav", "sample_rate": 16000]
        if disfluencyRemoval { parameters["disfluency_removal_enabled"] = true }
        return try JSONSerialization.data(withJSONObject: [
            "model": model, "input": ["messages": messages], "parameters": parameters,
        ])
    }

    // MARK: Response

    /// Recognised text, tolerant of the shapes DashScope has returned: top-level text,
    /// sentence(s), output.text, output.sentence(s), output.choices[].message.content
    /// (string or [{text}]) and the OpenAI-compatible choices[].message.content.
    static func parseText(_ data: Data) -> String? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func clean(_ s: String?) -> String? {
            let t = s?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return t.isEmpty ? nil : t
        }
        func content(_ v: Any?) -> String? {
            if let s = v as? String { return clean(s) }
            if let parts = v as? [[String: Any]] { return clean(parts.compactMap { $0["text"] as? String }.joined()) }
            return nil
        }
        func choices(_ v: Any?) -> String? {
            guard let list = v as? [[String: Any]] else { return nil }
            for choice in list {
                if let t = content((choice["message"] as? [String: Any])?["content"]) { return t }
            }
            return nil
        }
        func sentences(_ v: Any?) -> String? {
            guard let list = v as? [[String: Any]] else { return nil }
            return clean(list.compactMap { $0["text"] as? String }.joined())
        }
        let output = root["output"] as? [String: Any]
        if let t = clean(root["text"] as? String) { return t }
        if let t = clean((root["sentence"] as? [String: Any])?["text"] as? String) { return t }
        if let t = sentences(root["sentences"]) { return t }
        if let t = clean(output?["text"] as? String) { return t }
        if let t = clean((output?["sentence"] as? [String: Any])?["text"] as? String) { return t }
        if let t = sentences(output?["sentences"]) { return t }
        return choices(output?["choices"]) ?? choices(root["choices"])
    }

    /// Error text from either {"code","message"} or {"error":{"message"}} bodies.
    static func errorMessage(_ data: Data) -> String? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let error = root["error"] as? [String: Any], let m = error["message"] as? String, !m.isEmpty { return String(m.prefix(300)) }
        if root["code"] != nil, let m = root["message"] as? String, !m.isEmpty {
            // Returned for silence / no speech; show the same text as an empty result.
            return m.contains("NO_WORDS") ? "没有识别到文字，请重新录音。" : String(m.prefix(300))
        }
        return nil
    }

    // MARK: Silence

    /// True when a 16-bit PCM WAV recording is (nearly) digital silence, e.g. the built-in
    /// microphone while the lid is closed. Unparseable data is not treated as silent.
    static func isSilent(wav: Data, threshold: Int = VoiceASR.silencePeak) -> Bool {
        let bytes = [UInt8](wav)
        guard bytes.count > 12, bytes[0..<4].elementsEqual("RIFF".utf8) else { return false }
        func u32(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 | Int(bytes[i + 2]) << 16 | Int(bytes[i + 3]) << 24 }
        var i = 12
        while i + 8 <= bytes.count {
            let size = u32(i + 4)
            if bytes[i..<i + 4].elementsEqual("data".utf8) {
                let start = i + 8
                let end = min(bytes.count, start + size)
                var j = start
                while j + 1 < end {
                    let s = Int(Int16(bitPattern: UInt16(bytes[j]) | UInt16(bytes[j + 1]) << 8))
                    if abs(s) >= threshold { return false }
                    j += 2
                }
                return end > start
            }
            i += 8 + size + (size & 1)
        }
        return false
    }

    // MARK: Context

    static let maxPrimaryContextMessages = 3

    private static func normalized(_ raw: String) -> String {
        raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    /// Builds context turns (each at most 400 characters, at most 5 in total), ordered from least to
    /// most important: in tests the last turns before the audio decide ambiguous homophones, and
    /// unrelated text placed after the key terms made recognition worse.
    /// `primary` snippets (selected text, focused field, draft, window title) get a turn each, up to
    /// 3, because a short focused turn steers recognition better than one long mixed turn.
    /// `secondary` snippets (other visible text) are packed into the remaining turns.
    /// Whitespace is collapsed and duplicates, or snippets contained in an earlier one, are dropped.
    static func contextMessages(primary: [String], secondary: [String] = [],
                                limit: Int = VoiceASR.maxContextCharactersPerMessage,
                                maxMessages: Int = VoiceASR.maxContextMessages) -> [String] {
        var seen: [String] = []
        func fresh(_ raw: String) -> String? {
            let text = normalized(raw)
            guard text.count >= 2, !seen.contains(where: { $0.contains(text) }) else { return nil }
            seen.append(text)
            return text
        }
        var messages: [String] = []
        var overflow: [String] = []
        for raw in primary {
            guard messages.count < min(maxPrimaryContextMessages, maxMessages) else { overflow.append(raw); continue }
            if let text = fresh(raw) { messages.append(String(text.prefix(limit))) }
        }
        var packed: [String] = []
        for raw in overflow + secondary {
            guard let text = fresh(raw) else { continue }
            let piece = String(text.prefix(limit))
            if let last = packed.last, last.count + 1 + piece.count <= limit {
                packed[packed.count - 1] = last + " " + piece
            } else if messages.count + packed.count < maxMessages {
                packed.append(piece)
            } else { break }
        }
        // The turns closest to the audio weigh most, so emit the strongest hints last.
        return Array((messages + packed).reversed())
    }
}
