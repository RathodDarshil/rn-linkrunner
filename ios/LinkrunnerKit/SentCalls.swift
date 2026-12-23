import Foundation

/// Calls that apps repeat with the same data on every open.
enum RepeatedCall: String, CaseIterable, Sendable {
    case pushToken = "push_token"
    case userData = "user_data"
    case integrations = "integrations"

    private static let dayMs: Int64 = 24 * 60 * 60 * 1000

    init?(kind: QueuedRequestKind) {
        guard let call = Self.allCases.first(where: { $0.kind == kind }) else { return nil }
        self = call
    }

    var kind: QueuedRequestKind {
        switch self {
        case .pushToken: return .pushToken
        case .userData: return .setUserData
        case .integrations: return .integrations
        }
    }

    /// The part of the request that decides whether a call is a repeat.
    private var field: String {
        switch self {
        case .pushToken: return "push_token"
        case .userData: return "user_data"
        case .integrations: return "integration_info"
        }
    }

    var resendAfterMs: Int64 { self == .pushToken ? 7 * Self.dayMs : Self.dayMs }

    /// The server passes attribution on with these calls and can still be working it out for a new install, so early ones do not count.
    var settledAfterInstallMs: Int64 { self == .pushToken ? 0 : Self.dayMs }

    /// Other calls that change the same data on the server.
    var changedBy: [QueuedRequestKind] { self == .userData ? [.signup, .setCustomerUserId] : [] }

    /// The same data gives the same text before and after it was saved in the queue.
    func text(of body: SendableDictionary) -> String? {
        guard let install = body["install_instance_id"] as? String, let value = body[field],
              JSONSerialization.isValidJSONObject([install, value]),
              let data = try? JSONSerialization.data(withJSONObject: [install, value], options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func key(projectToken: String?, body: SendableDictionary) -> String? {
        guard let projectToken = projectToken, let text = text(of: body) else { return nil }
        return AttributionAnswers.key([projectToken, text])
    }
}

/// Remembers the last data of each call the server accepted, as a hash, so an unchanged repeat is not sent again.
struct SentCalls: @unchecked Sendable {
    private let defaults: UserDefaults
    private let clock: @Sendable () -> Int64

    init(
        defaults: UserDefaults = .standard,
        clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.defaults = defaults
        self.clock = clock
    }

    static func sentKey(_ call: RepeatedCall) -> String { "linkrunner_\(call.rawValue)_sent" }
    static func sentAtKey(_ call: RepeatedCall) -> String { sentKey(call) + "_at" }

    func isCurrent(_ call: RepeatedCall, key: String, installedAt: Int64) -> Bool {
        guard defaults.string(forKey: Self.sentKey(call)) == key,
              let sentAt = (defaults.object(forKey: Self.sentAtKey(call)) as? NSNumber)?.int64Value else { return false }
        if call.settledAfterInstallMs > 0 && sentAt - installedAt < call.settledAfterInstallMs { return false }
        // A time in the future means the device clock moved back, so the call is sent again.
        return (0..<call.resendAfterMs).contains(clock() - sentAt)
    }

    func onAccepted(_ kind: QueuedRequestKind, body: SendableDictionary) {
        for call in RepeatedCall.allCases {
            if call.kind == kind, let key = call.key(projectToken: body["token"] as? String, body: body) {
                // The time goes first, so a new key is never paired with a missing time.
                defaults.set(NSNumber(value: clock()), forKey: Self.sentAtKey(call))
                defaults.set(key, forKey: Self.sentKey(call))
            } else if call.changedBy.contains(kind) {
                forget(call)
            }
        }
    }

    /// A deep link can change the attribution that goes out with these calls.
    func onDeeplink() {
        RepeatedCall.allCases.filter { $0.settledAfterInstallMs > 0 }.forEach(forget)
    }

    private func forget(_ call: RepeatedCall) { defaults.removeObject(forKey: Self.sentKey(call)) }
}

/// Queues a repeated call only when the newest one, waiting in the queue or already accepted, has different data.
final class RepeatedCallQueue: @unchecked Sendable {
    private let store: EventQueueStore
    private let sent: SentCalls
    private let installedAt: @Sendable () -> Int64
    private let lock = NSLock()

    init(store: EventQueueStore, sent: SentCalls = SentCalls(), installedAt: @escaping @Sendable () -> Int64) {
        self.store = store
        self.sent = sent
        self.installedAt = installedAt
    }

    /// `insert` runs under the lock, so two calls with the same data never both queue it.
    func queueIfNeeded(_ call: RepeatedCall, body: SendableDictionary, projectToken: String?, insert: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        if !isRepeat(call, body: body, projectToken: projectToken) { insert() }
    }

    /// Call before the row is deleted, so the last data is always known from the queue or from here.
    func onAccepted(_ kind: QueuedRequestKind, body: SendableDictionary) {
        sent.onAccepted(kind, body: body)
    }

    func onDeeplink() { sent.onDeeplink() }

    /// A failed check sends the call.
    private func isRepeat(_ call: RepeatedCall, body: SendableDictionary, projectToken: String?) -> Bool {
        guard let text = call.text(of: body), let key = call.key(projectToken: projectToken, body: body) else { return false }
        let newest: QueuedRequest?
        do { newest = try store.newest(kinds: ([call.kind] + call.changedBy).map(\.rawValue)) } catch { return false }
        if let row = newest {
            guard row.kind == call.kind.rawValue,
                  let waiting = (try? JSONSerialization.jsonObject(with: Data(row.payload.utf8))) as? SendableDictionary else { return false }
            return call.text(of: waiting) == text
        }
        return sent.isCurrent(call, key: key, installedAt: installedAt())
    }
}
