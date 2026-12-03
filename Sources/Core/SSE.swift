import Foundation

struct SSEEvent: Equatable, Sendable {
    var event: String?
    var data: String
}

/// Line-oriented Server-Sent-Events parser. Each `data:` line is dispatched immediately,
/// which works whether or not the transport preserves blank separator lines.
struct SSELineParser {
    private var pendingEvent: String?
    private(set) var sawSSE = false
    private(set) var nonSSELines: [String] = []

    mutating func feed(line rawLine: String) -> SSEEvent? {
        var line = rawLine
        if line.hasSuffix("\r") { line.removeLast() }
        if line.isEmpty { pendingEvent = nil; return nil }
        if line.hasPrefix(":") { sawSSE = true; return nil }
        if line.hasPrefix("event:") {
            sawSSE = true
            pendingEvent = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            return nil
        }
        if line.hasPrefix("data:") {
            sawSSE = true
            var payload = String(line.dropFirst(5))
            if payload.hasPrefix(" ") { payload.removeFirst() }
            let ev = SSEEvent(event: pendingEvent, data: payload)
            pendingEvent = nil
            return ev
        }
        if line.hasPrefix("id:") || line.hasPrefix("retry:") { sawSSE = true; return nil }
        nonSSELines.append(line)
        return nil
    }
}
