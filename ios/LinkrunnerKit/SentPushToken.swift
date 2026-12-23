import Foundation

/// Remembers the last push token the server accepted, as a hash, so an unchanged token is not sent again on every push.
struct SentPushToken: @unchecked Sendable {
    static let resendAfterMs: Int64 = 7 * 24 * 60 * 60 * 1000
    static let sentKey = "linkrunner_push_token_sent"
    static let sentAtKey = "linkrunner_push_token_sent_at"

    private let defaults: UserDefaults
    private let clock: @Sendable () -> Int64

    init(
        defaults: UserDefaults = .standard,
        clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.defaults = defaults
        self.clock = clock
    }

    func isCurrent(_ key: String) -> Bool {
        guard defaults.string(forKey: Self.sentKey) == key,
              let sentAt = (defaults.object(forKey: Self.sentAtKey) as? NSNumber)?.int64Value else { return false }
        // A time in the future means the device clock moved back, so the token is sent again.
        return (0..<Self.resendAfterMs).contains(clock() - sentAt)
    }

    func onSent(_ key: String) {
        // The time goes first, so a new key is never paired with a missing time.
        defaults.set(NSNumber(value: clock()), forKey: Self.sentAtKey)
        defaults.set(key, forKey: Self.sentKey)
    }

    static func key(projectToken: String, installId: String, pushToken: String) -> String {
        AttributionAnswers.key([projectToken, installId, pushToken])
    }
}

/// Queues a push token only when the newest one, waiting in the queue or already accepted, is different.
final class PushTokenQueue: @unchecked Sendable {
    private let store: EventQueueStore
    private let sent: SentPushToken
    private let lock = NSLock()
    /// What the last queued token was for; guarded by lock.
    private var lastQueuedKey: String?

    init(store: EventQueueStore, sent: SentPushToken = SentPushToken()) {
        self.store = store
        self.sent = sent
    }

    /// `insert` runs under the lock, so two calls with the same token never both queue it.
    func queueIfNeeded(_ body: SendableDictionary, projectToken: String?, insert: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        let key = Self.key(body, projectToken: projectToken)
        guard needsSending(body, key: key) else { return }
        insert()
        lastQueuedKey = key
    }

    /// Call before the row is deleted, so the token is always known from the queue or from here.
    func onSent(_ body: SendableDictionary) {
        guard let key = Self.key(body, projectToken: body["token"] as? String) else { return }
        sent.onSent(key)
    }

    /// A failed check sends the token.
    private func needsSending(_ body: SendableDictionary, key: String?) -> Bool {
        guard let key = key else { return true }
        let newest: QueuedRequest?
        do { newest = try store.newest(kind: QueuedRequestKind.pushToken.rawValue) } catch { return true }
        if let row = newest {
            // A row being sent right now can still be for the previous project.
            if let queued = lastQueuedKey, queued != key { return true }
            let waiting = (try? JSONSerialization.jsonObject(with: Data(row.payload.utf8))) as? SendableDictionary
            return !["push_token", "install_instance_id"].allSatisfy { field in
                guard let value = body[field] as? String else { return false }
                return waiting?[field] as? String == value
            }
        }
        return !sent.isCurrent(key)
    }

    private static func key(_ body: SendableDictionary, projectToken: String?) -> String? {
        guard let projectToken = projectToken, let installId = body["install_instance_id"] as? String,
              let pushToken = body["push_token"] as? String else { return nil }
        return SentPushToken.key(projectToken: projectToken, installId: installId, pushToken: pushToken)
    }
}
