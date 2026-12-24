import Foundation

/// Answers `getAttributionData` from the device when the answer has settled or the app is in the background.
final class AttributionAnswers: @unchecked Sendable {
    typealias Fetch = @Sendable () async throws -> SendableDictionary

    static let settledAfterMs: Int64 = 24 * 60 * 60 * 1000
    static let answerKey = "linkrunner_attribution_answer"
    static let answerForKey = "linkrunner_attribution_answer_for"
    static let receivedAtKey = "linkrunner_attribution_answer_received_at"

    private let defaults: UserDefaults
    private let isOnScreen: @Sendable () async -> Bool
    private let currentOpen: @Sendable () -> Int
    private let clock: @Sendable () -> Int64
    private let refreshDelayMs: @Sendable () -> UInt64

    private let lock = NSLock()
    private var clears = 0
    private var refreshedOpen: Int?

    init(
        defaults: UserDefaults = .standard,
        isOnScreen: @escaping @Sendable () async -> Bool,
        currentOpen: @escaping @Sendable () -> Int,
        clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        refreshDelayMs: @escaping @Sendable () -> UInt64 = { UInt64.random(in: 5_000...30_000) }
    ) {
        self.defaults = defaults
        self.isOnScreen = isOnScreen
        self.currentOpen = currentOpen
        self.clock = clock
        self.refreshDelayMs = refreshDelayMs
    }

    /// `key` covers every setting the answer depends on, so changing one makes the saved answer unusable.
    func get(key: String, installedAt: Int64, fetch: @escaping Fetch) async throws -> SendableDictionary {
        guard let saved = read(key) else { return try await fetchAndSave(key, fetch) }
        guard await isOnScreen() else { return saved.answer }
        // An answer received in the first day can still change.
        guard saved.receivedAt - installedAt >= Self.settledAfterMs else { return try await fetchAndSave(key, fetch) }
        refreshLater(key, fetch)
        return saved.answer
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        clears += 1
        defaults.removeObject(forKey: Self.answerKey)
        defaults.removeObject(forKey: Self.answerForKey)
    }

    static func key(_ parts: [String]) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "|").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func read(_ key: String) -> (answer: SendableDictionary, receivedAt: Int64)? {
        lock.lock(); defer { lock.unlock() }
        guard defaults.string(forKey: Self.answerForKey) == key, let data = defaults.data(forKey: Self.answerKey),
              let answer = (try? JSONSerialization.jsonObject(with: data)) as? SendableDictionary else { return nil }
        return (answer, (defaults.object(forKey: Self.receivedAtKey) as? NSNumber)?.int64Value ?? 0)
    }

    private func clearCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return clears
    }

    private func fetchAndSave(_ key: String, _ fetch: Fetch) async throws -> SendableDictionary {
        let clearsBefore = clearCount()
        let answer = try await fetch()
        save(key, answer, ifClearsAre: clearsBefore)
        return answer
    }

    /// An answer asked for before a clear is already out of date.
    private func save(_ key: String, _ answer: SendableDictionary, ifClearsAre clearsBefore: Int) {
        guard JSONSerialization.isValidJSONObject(answer), let data = try? JSONSerialization.data(withJSONObject: answer) else { return }
        lock.lock(); defer { lock.unlock() }
        guard clears == clearsBefore else { return }
        defaults.set(data, forKey: Self.answerKey)
        defaults.set(NSNumber(value: clock()), forKey: Self.receivedAtKey)
        defaults.set(key, forKey: Self.answerForKey)
    }

    /// Once per app open, and only if the app is still on screen and nothing was cleared when the delay ends.
    private func refreshLater(_ key: String, _ fetch: @escaping Fetch) {
        let open = currentOpen()
        let clearsBefore = clearCount()
        lock.lock()
        let alreadyRefreshed = refreshedOpen == open
        refreshedOpen = open
        lock.unlock()
        guard !alreadyRefreshed else { return }
        Task {
            try? await Task.sleep(nanoseconds: refreshDelayMs() * 1_000_000)
            guard currentOpen() == open, clearCount() == clearsBefore, await isOnScreen() else { return }
            _ = try? await fetchAndSave(key, fetch)
        }
    }
}
