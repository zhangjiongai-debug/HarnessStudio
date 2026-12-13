import Foundation
import Combine

struct ChatGPTQuota: Equatable {
    let used: Double
    let reset: Date?
    let received: Date

    static func parse(_ http: HTTPURLResponse, now: Date = Date()) -> [Int: Self] {
        var result: [Int: Self] = [:]
        for tier in ["primary", "secondary"] {
            func number(_ key: String) -> Double? {
                http.value(forHTTPHeaderField: "x-codex-\(tier)-\(key)").flatMap(Double.init)
            }
            guard let minutes = number("window-minutes"), minutes == 300 || minutes == 10080,
                  let used = number("used-percent"), (0...100).contains(used) else { continue }
            let reset = number("reset-at").flatMap { seconds -> Date? in
                guard seconds > 0, seconds < 253402300800 else { return nil }
                return Date(timeIntervalSince1970: seconds)
            }
            result[Int(minutes)] = Self(used: used, reset: reset, received: now)
        }
        return result
    }

    func valid(at date: Date) -> Bool { date < (reset ?? received.addingTimeInterval(300)) }
}

@MainActor
final class ChatGPTQuotaStore: ObservableObject {
    static let shared = ChatGPTQuotaStore()
    @Published private(set) var values: [UUID: [Int: ChatGPTQuota]] = [:]
    @Published private(set) var loading: Set<UUID> = []
    @Published private(set) var message: [UUID: String] = [:]
    private var nextCheck: [UUID: Date] = [:]

    func clear(_ id: UUID) {
        values[id] = nil
        message[id] = nil
        nextCheck[id] = nil
    }

    @discardableResult
    func receive(_ http: HTTPURLResponse, id: UUID, token: String) -> Bool {
        let incoming = ChatGPTQuota.parse(http)
        guard !incoming.isEmpty, ChatGPTAuthManager.shared.credential(for: id)?.accessToken == token else { return false }
        values[id, default: [:]].merge(incoming) { _, new in new }
        message[id] = nil
        return true
    }

    // Only probe the public model list. Never spend inference tokens to refresh a badge.
    func refresh(_ id: UUID, manual: Bool = false) async {
        let auth = ChatGPTAuthManager.shared
        guard !loading.contains(id), manual || (nextCheck[id] ?? .distantPast) <= Date(),
              auth.credential(for: id)?.planUsageEnabled == true else { return }
        loading.insert(id)
        defer { loading.remove(id) }
        nextCheck[id] = Date().addingTimeInterval(300)
        do {
            let token = try await auth.accessToken(for: id)
            var request = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (_, response) = try await URLSession.shared.data(for: request)
            guard auth.credential(for: id)?.accessToken == token, let http = response as? HTTPURLResponse else { return }
            if !receive(http, id: id, token: token) {
                if (200..<300).contains(http.statusCode) {
                    nextCheck[id] = .distantFuture
                    message[id] = "模型列表未返回额度。对话时会再次检查。"
                } else { message[id] = "刷新失败（HTTP \(http.statusCode)）" }
            }
        } catch {
            if Task.isCancelled { nextCheck[id] = nil }
            else { message[id] = "刷新失败，请稍后重试。" }
        }
    }
}
