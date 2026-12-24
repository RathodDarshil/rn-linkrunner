import Foundation
import SQLite3

/// A request waiting to be sent. The payload never contains the project token.
struct QueuedRequest: Equatable, Sendable {
    let id: Int64
    let kind: String
    let payload: String
    let createdAt: Int64
    let attempts: Int
    let nextAttemptAt: Int64
    let priority: Int
    /// 401 and 403 answers so far; offline and server failures must not use up these tries.
    var authFailures = 0
    /// Hash of the project token this was saved for; nil when saved by an older SDK version.
    var project: String?
}

/// The project the app uses now, as a hash of its token; nil until `initialize`.
final class CurrentProject: @unchecked Sendable {
    @Synchronized private(set) var id: String?

    func use(token: String) { id = Self.id(token: token) }

    static func id(token: String) -> String { AttributionAnswers.key([token]) }
}

/// The database cannot be read right now, so it is not known what is in it.
struct QueueUnavailable: Error {}

/// Durable FIFO of SDK requests backed by SQLite, with a bounded in-memory fallback.
/// Rows saved for another project stay here but are not read until the app uses that project again.
final class EventQueueStore: @unchecked Sendable {
    static let maxRows = 5_000
    static let maxBytes = 5 * 1024 * 1024
    static let maxMemoryRows = 500
    static let maxMemoryBytes = 1024 * 1024
    static let maxPayloadBytes = 256 * 1024
    static let ttlMs: Int64 = 7 * 24 * 60 * 60 * 1000

    /// Pause between tries to open a database that is locked or unwritable.
    static let reopenIntervalMs: Int64 = 30_000

    static let priorityHigh = 0
    static let priorityLow = 1
    private static let initKind = QueuedRequestKind.initialize.rawValue

    private let fileURLProvider: @Sendable () -> URL?
    private let rowLimit: Int
    private let byteLimit: Int
    private let memoryRowLimit: Int
    private let clock: @Sendable () -> Int64
    private let project: @Sendable () -> String?
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var recreated = false
    private var nextOpenAt = Int64.min
    /// Rows already sent whose delete failed; hidden from the sender until the delete works.
    private var pendingDeletes: Set<Int64> = []
    /// Disk ids of memory rows saved while the sender may still hold their memory id.
    private var movedIds: [Int64: Int64] = [:]
    private var memory: [QueuedRequest] = []
    private var nextMemoryId: Int64 = -1

    /// The path is resolved on first use; nil keeps everything in memory.
    init(fileURL: @escaping @Sendable () -> URL?, maxRows: Int = maxRows, maxBytes: Int = maxBytes, maxMemoryRows: Int = maxMemoryRows,
         clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
         project: @escaping @Sendable () -> String? = { nil }) {
        self.fileURLProvider = fileURL
        self.project = project
        self.clock = clock
        self.rowLimit = maxRows
        self.byteLimit = maxBytes
        self.memoryRowLimit = maxMemoryRows
    }

    convenience init(fileURL: URL?, maxRows: Int = maxRows, maxBytes: Int = maxBytes, maxMemoryRows: Int = maxMemoryRows) {
        self.init(fileURL: { fileURL }, maxRows: maxRows, maxBytes: maxBytes, maxMemoryRows: maxMemoryRows)
    }

    deinit {
        if let db = db { sqlite3_close(db) }
    }

    private static let databaseName = "request_queue.sqlite"
    private static let databaseSuffixes = ["", "-wal", "-shm"]

    static func defaultFileURL() -> URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        var dir = support.appendingPathComponent("Linkrunner", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            #if os(iOS)
            // Keeps the queue writable while the phone is locked, even in an app that sets complete protection.
            for path in [dir.path] + databaseSuffixes.map({ dir.appendingPathComponent(databaseName).path + $0 }) {
                try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
            }
            #endif
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try dir.setResourceValues(values)
        } catch {
            return nil
        }
        return dir.appendingPathComponent(databaseName)
    }

    var isPersistent: Bool {
        lock.lock(); defer { lock.unlock() }
        return openIfNeeded() != nil
    }

    // MARK: - Writes

    /// False when the queue is full and a plain event would have pushed out something more important.
    @discardableResult
    func insert(kind: String, payload: String, priority: Int, now: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let db = openIfNeeded() else {
            return insertInMemory(kind: kind, payload: payload, priority: priority, now: now)
        }
        guard makeRoom(db: db, incomingBytes: payload.utf8.count, incomingPriority: priority) else { return false }
        let row = QueuedRequest(id: 0, kind: kind, payload: payload, createdAt: now, attempts: 0, nextAttemptAt: now, priority: priority,
                                project: project())
        if insertOnDisk(db, row) == nil {
            closeForNow()
            return insertInMemory(kind: kind, payload: payload, priority: priority, now: now)
        }
        return true
    }

    private func insertOnDisk(_ db: OpaquePointer, _ row: QueuedRequest) -> Int64? {
        let sql = "INSERT INTO queue (kind, payload, created_at, attempts, next_attempt_at, priority, auth_failures, project) VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        bindText(stmt, 1, row.kind)
        bindText(stmt, 2, row.payload)
        sqlite3_bind_int64(stmt, 3, row.createdAt)
        sqlite3_bind_int(stmt, 4, Int32(clamping: row.attempts))
        sqlite3_bind_int64(stmt, 5, row.nextAttemptAt)
        sqlite3_bind_int(stmt, 6, Int32(row.priority))
        sqlite3_bind_int(stmt, 7, Int32(clamping: row.authFailures))
        // A value left out is saved as NULL.
        if let project = row.project { bindText(stmt, 8, project) }
        return sqlite3_step(stmt) == SQLITE_DONE ? sqlite3_last_insert_rowid(db) : nil
    }

    func delete(id: Int64) { delete(ids: [id]) }

    func delete(ids: [Int64]) {
        lock.lock(); defer { lock.unlock() }
        let ids = Set(ids.map { movedIds.removeValue(forKey: $0) ?? $0 })
        memory.removeAll { ids.contains($0.id) }
        let saved = ids.filter { $0 > 0 }
        guard !saved.isEmpty else { return }
        pendingDeletes.formUnion(saved)
        guard let db = openIfNeeded() else { return }
        if !deletePending(db) { closeForNow() }
    }

    private func deletePending(_ db: OpaquePointer) -> Bool {
        guard !pendingDeletes.isEmpty else { return true }
        let ids = pendingDeletes.map(String.init).joined(separator: ",")
        guard execute(db, "DELETE FROM queue WHERE id IN (\(ids))") else { return false }
        pendingDeletes.removeAll()
        return true
    }

    func scheduleRetry(id: Int64, attempts: Int, nextAttemptAt: Int64, authFailures: Int = 0) {
        lock.lock(); defer { lock.unlock() }
        let id = movedIds.removeValue(forKey: id) ?? id
        if id < 0 {
            if let i = memory.firstIndex(where: { $0.id == id }) {
                let r = memory[i]
                memory[i] = QueuedRequest(id: r.id, kind: r.kind, payload: r.payload, createdAt: r.createdAt,
                                          attempts: attempts, nextAttemptAt: nextAttemptAt, priority: r.priority,
                                          authFailures: authFailures, project: r.project)
            }
            return
        }
        guard let db = openIfNeeded() else { return }
        // Without a saved delay the row would be sent again at once, so the database rests instead.
        if !execute(db, "UPDATE queue SET attempts = \(attempts), next_attempt_at = \(nextAttemptAt), auth_failures = \(authFailures) WHERE id = \(id)") {
            closeForNow()
        }
    }

    /// Makes every row due now, keeping its attempt count, and tries a closed database again.
    func resetBackoff(now: Int64) {
        lock.lock(); defer { lock.unlock() }
        nextOpenAt = .min
        memory = memory.map {
            QueuedRequest(id: $0.id, kind: $0.kind, payload: $0.payload, createdAt: $0.createdAt,
                          attempts: $0.attempts, nextAttemptAt: min($0.nextAttemptAt, now), priority: $0.priority,
                          authFailures: $0.authFailures, project: $0.project)
        }
        guard let db = openIfNeeded() else { return }
        execute(db, "UPDATE queue SET next_attempt_at = \(now) WHERE next_attempt_at > \(now)")
    }

    @discardableResult
    func purgeExpired(now: Int64) -> Int {
        lock.lock(); defer { lock.unlock() }
        let cutoff = now - Self.ttlMs
        let before = memory.count
        memory.removeAll { $0.createdAt < cutoff }
        var removed = before - memory.count
        guard let db = openIfNeeded() else { return removed }
        execute(db, "DELETE FROM queue WHERE created_at < \(cutoff)")
        removed += Int(sqlite3_changes(db))
        return removed
    }

    // MARK: - Reads

    /// Oldest row overall, or the oldest row of `kind` when given. Memory rows come after disk rows.
    func first(kind: String? = nil) -> QueuedRequest? {
        lock.lock(); defer { lock.unlock() }
        let saved = try? row(kinds: kind.map { [$0] }, newest: false)
        return saved ?? memory.first { isReadable($0) && (kind == nil || $0.kind == kind) }
    }

    /// The oldest rows while they are of this kind and fit in both limits. The first one is always returned.
    func leading(kind: String, maxRows: Int, maxBytes: Int) -> [QueuedRequest] {
        lock.lock(); defer { lock.unlock() }
        var bytes = 0
        var taken = 0
        let fits = { (row: QueuedRequest) -> Bool in
            bytes += row.payload.utf8.count
            taken += 1
            return row.kind == kind && (taken == 1 || bytes <= maxBytes)
        }
        // Memory has rows only while the database is closed.
        if let saved = try? rows(kinds: nil, newest: false, limit: maxRows, while: fits) { return saved }
        return Array(memory.filter(isReadable).prefix(maxRows).prefix(while: fits))
    }

    /// The row of these kinds that was saved last. Throws when the database cannot be read.
    func newest(kinds: [String]) throws -> QueuedRequest? {
        lock.lock(); defer { lock.unlock() }
        // Read first, since opening the database moves memory rows into it.
        let saved = Result { try row(kinds: kinds, newest: true) }
        return try memory.last { isReadable($0) && kinds.contains($0.kind) } ?? saved.get()
    }

    private func row(kinds: [String]?, newest: Bool) throws -> QueuedRequest? {
        try rows(kinds: kinds, newest: newest, limit: 1).first
    }

    private func rows(kinds: [String]?, newest: Bool, limit: Int, while fits: (QueuedRequest) -> Bool = { _ in true }) throws -> [QueuedRequest] {
        guard let db = openIfNeeded() else { throw QueueUnavailable() }
        var sql = "SELECT id, kind, payload, created_at, attempts, next_attempt_at, priority, auth_failures, project FROM queue WHERE \(readable)"
        if let kinds = kinds { sql += " AND kind IN (\(kinds.map { _ in "?" }.joined(separator: ",")))" }
        sql += " ORDER BY id \(newest ? "DESC" : "ASC") LIMIT \(pendingDeletes.count + limit)"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw QueueUnavailable() }
        for (i, kind) in (kinds ?? []).enumerated() { bindText(stmt, Int32(i + 1), kind) }
        var found: [QueuedRequest] = []
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            if !pendingDeletes.contains(sqlite3_column_int64(stmt, 0)) {
                let row = QueuedRequest(
                    id: sqlite3_column_int64(stmt, 0),
                    kind: String(cString: sqlite3_column_text(stmt, 1)),
                    payload: String(cString: sqlite3_column_text(stmt, 2)),
                    createdAt: sqlite3_column_int64(stmt, 3),
                    attempts: Int(sqlite3_column_int(stmt, 4)),
                    nextAttemptAt: sqlite3_column_int64(stmt, 5),
                    priority: Int(sqlite3_column_int(stmt, 6)),
                    authFailures: Int(sqlite3_column_int(stmt, 7)),
                    project: sqlite3_column_text(stmt, 8).map { String(cString: $0) }
                )
                guard fits(row) else { return found }
                found.append(row)
                if found.count == limit { return found }
            }
            status = sqlite3_step(stmt)
        }
        guard status == SQLITE_DONE else { throw QueueUnavailable() }
        return found
    }

    /// A hash holds only letters and digits, so it is safe inside the query.
    private var readable: String {
        guard let current = project() else { return "1" }
        return "(project IS NULL OR project = '\(current)')"
    }

    private func isReadable(_ row: QueuedRequest) -> Bool {
        guard let current = project(), let saved = row.project else { return true }
        return saved == current
    }

    func count() -> Int {
        lock.lock(); defer { lock.unlock() }
        var total = memory.filter(isReadable).count
        if let db = openIfNeeded() {
            total += Int(scalar(db, "SELECT COUNT(*) FROM queue WHERE \(readable)"))
        }
        return total
    }

    // MARK: - Internals

    private enum OpenResult {
        case opened(OpaquePointer)
        case corrupt
        /// Locked phone, full disk or a busy file: the rows in it are still good.
        case unavailable
    }

    private func openIfNeeded() -> OpaquePointer? {
        if let db = db { return db }
        let now = clock()
        guard now >= nextOpenAt else { return nil }
        guard let fileURL = fileURLProvider() else {
            nextOpenAt = now + Self.reopenIntervalMs
            return nil
        }
        var result = open(fileURL)
        if case .corrupt = result, !recreated {
            recreated = true
            removeFiles(fileURL)
            result = open(fileURL)
        }
        guard case .opened(let handle) = result, deletePending(handle), saveMemoryRows(handle) else {
            if case .opened(let handle) = result { sqlite3_close(handle) }
            nextOpenAt = now + Self.reopenIntervalMs
            return nil
        }
        db = handle
        return handle
    }

    /// Rows kept in memory while the database was closed go to disk, in order.
    private func saveMemoryRows(_ db: OpaquePointer) -> Bool {
        while let row = memory.first {
            guard let id = insertOnDisk(db, row) else { return false }
            movedIds[row.id] = id
            memory.removeFirst()
        }
        return true
    }

    private func open(_ url: URL) -> OpenResult {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard status == SQLITE_OK, let db = handle else {
            if let handle = handle { sqlite3_close(handle) }
            return Self.failure(status)
        }
        sqlite3_busy_timeout(db, 1_000)
        let schema = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS queue (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL,
            payload TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            attempts INTEGER NOT NULL DEFAULT 0,
            next_attempt_at INTEGER NOT NULL,
            priority INTEGER NOT NULL
        );
        """
        let ready = sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK && addMissingColumns(db)
        let failed = ready ? quickCheck(db) : Self.failure(sqlite3_errcode(db))
        if let failed = failed {
            sqlite3_close(db)
            return failed
        }
        return .opened(db)
    }

    /// Files made by older SDK versions do not have these columns. Those versions can still use the file with them.
    private func addMissingColumns(_ db: OpaquePointer) -> Bool {
        [("auth_failures", "INTEGER NOT NULL DEFAULT 0"), ("project", "TEXT")].allSatisfy { name, type in
            var stmt: OpaquePointer?
            let exists = sqlite3_prepare_v2(db, "SELECT \(name) FROM queue LIMIT 0", -1, &stmt, nil) == SQLITE_OK
            sqlite3_finalize(stmt)
            return exists || execute(db, "ALTER TABLE queue ADD COLUMN \(name) \(type)")
        }
    }

    /// Only these two codes mean the file itself is bad.
    private static func failure(_ status: Int32) -> OpenResult {
        let code = status & 0xff
        return code == SQLITE_CORRUPT || code == SQLITE_NOTADB ? .corrupt : .unavailable
    }

    /// Nil when the file is healthy.
    private func quickCheck(_ db: OpaquePointer) -> OpenResult? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW,
              let text = sqlite3_column_text(stmt, 0) else { return Self.failure(sqlite3_errcode(db)) }
        return String(cString: text) == "ok" ? nil : .corrupt
    }

    private func removeFiles(_ url: URL) {
        for suffix in Self.databaseSuffixes {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }

    /// Uses memory after a failed disk write until the next try to open the database.
    private func closeForNow() {
        if let handle = db { sqlite3_close(handle) }
        db = nil
        nextOpenAt = clock() + Self.reopenIntervalMs
    }

    private func insertInMemory(kind: String, payload: String, priority: Int, now: Int64) -> Bool {
        var bytes = memory.reduce(0) { $0 + $1.payload.utf8.count } + payload.utf8.count
        while !memory.isEmpty && (memory.count >= memoryRowLimit || bytes > Self.maxMemoryBytes) {
            let low = memory.firstIndex { $0.priority == Self.priorityLow }
            if low == nil && priority == Self.priorityLow { return false }
            let i = low ?? memory.firstIndex { $0.kind != Self.initKind } ?? 0
            bytes -= memory[i].payload.utf8.count
            memory.remove(at: i)
        }
        memory.append(QueuedRequest(id: nextMemoryId, kind: kind, payload: payload, createdAt: now,
                                    attempts: 0, nextAttemptAt: now, priority: priority, project: project()))
        nextMemoryId -= 1
        return true
    }

    /// Drops plain events first and an init last. False when that is not enough room for a plain event.
    private func makeRoom(db: OpaquePointer, incomingBytes: Int, incomingPriority: Int) -> Bool {
        var rows = Int(scalar(db, "SELECT COUNT(*) FROM queue"))
        var bytes = Int(scalar(db, "SELECT COALESCE(SUM(LENGTH(payload)), 0) FROM queue"))
        var dropped = 0
        defer {
            #if DEBUG
            if dropped > 0 { print("Linkrunner: queue full, dropped \(dropped) oldest requests") }
            #endif
        }
        while rows > 0 && (rows + 1 > rowLimit || bytes + incomingBytes > byteLimit) {
            var victim = scalar(db, "SELECT id FROM queue WHERE priority = \(Self.priorityLow) ORDER BY id ASC LIMIT 1")
            if victim == 0 {
                if incomingPriority == Self.priorityLow { return false }
                victim = scalar(db, "SELECT id FROM queue ORDER BY kind = '\(Self.initKind)' ASC, id ASC LIMIT 1")
            }
            guard victim != 0 else { return true }
            let size = Int(scalar(db, "SELECT LENGTH(payload) FROM queue WHERE id = \(victim)"))
            execute(db, "DELETE FROM queue WHERE id = \(victim)")
            rows -= 1
            bytes -= size
            dropped += 1
        }
        return true
    }

    private func scalar(_ db: OpaquePointer, _ sql: String) -> Int64 {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    @discardableResult
    private func execute(_ db: OpaquePointer, _ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, Self.transient)
    }
}
