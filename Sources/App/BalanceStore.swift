import Foundation

/// Per-profile account balances shown (dimmed) next to each model in the model picker.
/// Refreshed when the picker opens, cached for a minute, never blocks the UI.
@MainActor
final class BalanceStore: ObservableObject {
    static let cacheTTL: TimeInterval = 60
    static let errorTTL: TimeInterval = 15

    @Published private(set) var states: [UUID: BalanceState] = [:]

    private var fetchedAt: [UUID: Date] = [:]
    private var inFlight: Set<UUID> = []
    private var generation: [UUID: Int] = [:]
    private let session = BalanceAPI.makeSession()
    /// Test hook: replaces the network call.
    var fetcher: ((BalanceProvider, [String: String]) async throws -> BalanceResult)?

    func state(for profile: ProviderProfile) -> BalanceState? {
        guard BalanceProvider.detect(profile: profile) != nil else { return nil }
        return states[profile.id]
    }

    /// Forgets the cached value of a profile (call after its balance credentials or Base URL changed).
    func invalidate(profileID: UUID) {
        generation[profileID, default: 0] += 1
        fetchedAt[profileID] = nil
        inFlight.remove(profileID)
        states[profileID] = nil
    }

    /// Fetches whatever is stale (or everything when `force`). Profiles of vendors without balance support are skipped.
    func refresh(profiles: [ProviderProfile], force: Bool = false) {
        if frozen { return }
        // Profiles with identical vendor + credentials (e.g. two DeepSeek profiles) share one request.
        var groups: [String: (BalanceProvider, [String: String], [UUID])] = [:]
        for profile in profiles {
            guard let provider = BalanceProvider.detect(profile: profile) else { continue }
            let modelKey = provider.usesModelKey ? KeychainStore.load(account: profile.id.uuidString) : nil
            guard let creds = BalanceCredentialStore.credentials(for: provider, profile: profile, modelKey: modelKey) else {
                if states[profile.id] != .notConfigured { states[profile.id] = .notConfigured }
                fetchedAt[profile.id] = nil
                continue
            }
            if inFlight.contains(profile.id) { continue }
            if !force, let last = fetchedAt[profile.id] {
                var ttl = Self.cacheTTL
                switch states[profile.id] {
                case .ok: break
                case .failed: ttl = Self.errorTTL
                default: ttl = 0
                }
                if Date().timeIntervalSince(last) < ttl { continue }
            }
            let key = provider.rawValue + "|" + creds.keys.sorted().map { "\($0)=\(creds[$0]!)" }.joined(separator: "&")
            groups[key, default: (provider, creds, [])].2.append(profile.id)
        }
        for (_, group) in groups { start(provider: group.0, credentials: group.1, ids: group.2) }
    }

    private func start(provider: BalanceProvider, credentials: [String: String], ids: [UUID]) {
        var tokens: [UUID: Int] = [:]
        for id in ids {
            inFlight.insert(id)
            tokens[id] = generation[id, default: 0]
            // Keep the previous value on screen while refreshing; show … only the first time.
            if case .ok = states[id] {} else { states[id] = .loading }
        }
        let session = self.session
        let fetcher = self.fetcher
        Task { [weak self] in
            let outcome: BalanceState
            do {
                let result: BalanceResult
                if let fetcher { result = try await fetcher(provider, credentials) }
                else { result = try await BalanceAPI.fetch(provider: provider, credentials: credentials, session: session) }
                outcome = .ok(result)
            } catch let e as BalanceError {
                outcome = .failed(e.message)
            } catch {
                outcome = .failed("查询失败")
            }
            guard let self else { return }
            for id in ids where self.generation[id, default: 0] == tokens[id] {
                self.inFlight.remove(id)
                self.fetchedAt[id] = Date()
                self.states[id] = outcome
            }
        }
    }

    /// Snapshot/testing hook.
    func setStatesForPreview(_ new: [UUID: BalanceState]) { states = new; frozen = true }
    private var frozen = false
}
