import Foundation

/// Times in requests: UTC with milliseconds, like 2026-01-31T10:15:30.000Z.
enum WireTime {
    static func string(_ timeMs: Int64) -> String {
        let seconds = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(timeMs / 1000)))
        return seconds.replacingOccurrences(of: "Z", with: String(format: ".%03dZ", Int(timeMs % 1000)))
    }
}

/// Reads how long the server asked to wait, as seconds or a date.
enum RetryAfter {
    static let minMs: Int64 = 1_000
    static let maxMs: Int64 = 6 * 60 * 60 * 1000

    static func ms(from response: HTTPURLResponse, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Int64? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) else { return nil }
        if let seconds = Int64(value) { return clamp(min(max(seconds, 0), maxMs / 1000) * 1000) }
        guard let until = date(value) else { return nil }
        // Measured from the server's own clock, since the phone's can be wrong.
        return clamp(until - (response.value(forHTTPHeaderField: "Date").flatMap(date) ?? now))
    }

    private static func clamp(_ ms: Int64) -> Int64 { min(max(ms, minMs), maxMs) }

    private static func date(_ value: String) -> Int64? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { Int64($0.timeIntervalSince1970 * 1000) }
    }
}

/// The time the server asked to be left alone until. It outlives the process, and opening the app does not end it.
struct ServerPause: @unchecked Sendable {
    static let fromKey = "linkrunner_server_pause_from"
    static let untilKey = "linkrunner_server_pause_until"
    private static let clockSlackMs: Int64 = 60_000

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func start(now: Int64, waitMs: Int64) {
        defaults.set(NSNumber(value: now), forKey: Self.fromKey)
        defaults.set(NSNumber(value: now + waitMs), forKey: Self.untilKey)
    }

    /// Nil when nothing is paused. A clock moved back past the start would stretch the pause, so it ends it.
    func until(now: Int64) -> Int64? {
        guard let from = (defaults.object(forKey: Self.fromKey) as? NSNumber)?.int64Value,
              let until = (defaults.object(forKey: Self.untilKey) as? NSNumber)?.int64Value,
              now < until, now > from - Self.clockSlackMs else { return nil }
        return until
    }
}
