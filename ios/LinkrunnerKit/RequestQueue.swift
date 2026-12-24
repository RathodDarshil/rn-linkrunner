import Foundation

/// What the queue sends. The raw value is stored with each row.
enum QueuedRequestKind: String, CaseIterable, Sendable {
    case initialize = "init"
    case signup = "signup"
    case setUserData = "set_user_data"
    case setCustomerUserId = "set_customer_user_id"
    case integrations = "integrations"
    case event = "event"
    case capturePayment = "capture_payment"
    case removePayment = "remove_payment"
    case pushToken = "push_token"

    var endpoint: String {
        switch self {
        case .initialize: return "/api/client/init"
        case .signup: return "/api/client/trigger"
        case .setUserData: return "/api/client/set-user-data"
        case .setCustomerUserId: return "/api/client/customer-user-id"
        case .integrations: return "/api/client/integrations"
        case .event: return "/api/client/capture-event"
        case .capturePayment: return "/api/client/capture-payment"
        case .removePayment: return "/api/client/remove-captured-payment"
        case .pushToken: return "/api/client/update-push-token"
        }
    }

    /// Takes several events in one request.
    static let eventBatchEndpoint = "/api/client/capture-event/batch"

    /// Source label for SKAN updates read from this request's response.
    var skanSource: String? {
        switch self {
        case .signup: return "signup"
        case .event: return "event"
        case .capturePayment: return "payment"
        default: return nil
        }
    }

    /// Whether the server dates this request, so it needs to know when it happened.
    var hasTime: Bool { self == .event || self == .capturePayment }
}

/// A call made before `initialize`, complete except for its device data.
struct HeldRequest {
    let kind: QueuedRequestKind
    let body: SendableDictionary
    let priority: Int
}

/// Calls made before `initialize`, in order. Memory only, so no request is saved for an app that never initializes.
final class HeldRequests: @unchecked Sendable {
    private let maxRequests: Int
    private let lock = NSLock()
    private var requests: [HeldRequest] = []
    private var released = false
    private var saving: Task<Void, Never>?

    init(maxRequests: Int = 500) {
        self.maxRequests = maxRequests
    }

    /// False once `initialize` has set the token: the caller then queues the request itself.
    func hold(_ request: HeldRequest) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !released else { return false }
        if requests.count >= maxRequests {
            let low = requests.firstIndex { $0.priority == EventQueueStore.priorityLow }
            // A plain event never pushes out a payment or a signup.
            if low == nil && request.priority == EventQueueStore.priorityLow { return true }
            requests.remove(at: low ?? 0)
        }
        requests.append(request)
        return true
    }

    /// Hands the held calls over once. A newer call waits for `saving`, so it never overtakes them.
    func release(_ save: ([HeldRequest]) -> Task<Void, Never>) {
        lock.lock(); defer { lock.unlock() }
        released = true
        guard !requests.isEmpty else { return }
        saving = save(requests)
        requests = []
    }

    func waitUntilSaved() async {
        await currentSave()?.value
    }

    private func currentSave() -> Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }
        return saving
    }
}

/// Holds non-init requests until the backend has answered init for this install.
final class InitGate: @unchecked Sendable {
    static let storageKey = "linkrunner_init_sent_install_id"

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var sentInstallId: String?
    private var releasedForProcess = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.sentInstallId = defaults.string(forKey: Self.storageKey)
    }

    func isSent(installId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sentInstallId == installId
    }

    /// Sent, rejected, or given up on for this process.
    func isOpen(installId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sentInstallId == installId || releasedForProcess
    }

    func markSent(installId: String) {
        lock.lock()
        sentInstallId = installId
        lock.unlock()
        defaults.set(installId, forKey: Self.storageKey)
    }

    /// A rejected or long-missing init must not hold other requests forever.
    func release() {
        lock.lock(); defer { lock.unlock() }
        releasedForProcess = true
    }

    func waitUntilOpen(installId: String, timeoutMs: Int) async {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while !isOpen(installId: installId) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}

enum QueueSendOutcome: Equatable {
    case sent
    case retry
    case drop
}

/// What the server answered.
struct QueueAnswer {
    let status: Int
    var json: SendableDictionary?
    /// How long the server asked to wait, when it did.
    var retryAfterMs: Int64?
}

/// The single sender that drains `EventQueueStore` while the process is alive.
actor RequestQueueSender {
    typealias Transport = @Sendable (_ endpoint: String, _ body: SendableDictionary) async throws -> QueueAnswer

    struct Config: Sendable {
        var minIntervalMs: Int64 = 100
        /// The gateway takes up to 100 events and 1 MB in one request.
        var maxBatchEvents = 50
        var maxBatchBytes = 500 * 1024
        var fullBatchIntervalMs: Int64 = 1_000
        /// Events whose batch got this many server errors go one by one, so one bad event cannot hold back the rest.
        var maxBatchErrors = 2
        var backoffMinMs: Int64 = 1_000
        var backoffBaseMs: Int64 = 30_000
        /// Attribution and deferred deep links of a new install wait for its first init.
        var firstInitBackoffBaseMs: Int64 = 2_000
        var backoffMaxMs: Int64 = 300_000
        /// iOS gives a background task about 30 seconds, so shorter waits are waited out when the user leaves the app.
        var backgroundWaitMs: Int64 = 20_000
        var initWaitMs: Int64 = 30_000
        /// A 401 or 403 can be a short key or firewall problem, so it gets a few tries.
        var maxAuthAttempts = 5
        var gatePollMs: Int64 = 200
    }

    private let store: EventQueueStore
    private let gate: InitGate
    private let transport: Transport
    private let tokenProvider: @Sendable () -> String?
    private let installIdProvider: @Sendable () async -> String
    private let enrich: @Sendable (_ body: SendableDictionary, _ endpoint: String) -> SendableDictionary
    /// Gets one response for each accepted call, in the order the calls were made.
    private let onResponses: @Sendable (_ kind: QueuedRequestKind, _ responses: [SendableDictionary]) async -> Void
    /// Runs before the sent row is deleted.
    private let onSent: @Sendable (_ kind: QueuedRequestKind, _ body: SendableDictionary) -> Void
    private let clock: @Sendable () -> Int64
    /// A new install whose first init is not saved yet, for example while the tracking prompt is open.
    private let firstInitPending: @Sendable () -> Bool
    private let serverPause: ServerPause
    private let config: Config

    private var loopTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    private var wakePending = false
    private var resetPending = false
    private var lastSendAt: Int64 = 0
    private var sendIntervalMs: Int64
    /// The server does not take batches, so events go one by one until the app restarts.
    private var batchRefused = false
    private var batchErrors: [Int64: Int] = [:]
    private var gateWaitStartedAt: Int64?
    private var idleHandler: (@Sendable () -> Void)?

    init(
        store: EventQueueStore,
        gate: InitGate,
        transport: @escaping Transport,
        tokenProvider: @escaping @Sendable () -> String?,
        installIdProvider: @escaping @Sendable () async -> String,
        enrich: @escaping @Sendable (SendableDictionary, String) -> SendableDictionary = { body, _ in body },
        onResponses: @escaping @Sendable (QueuedRequestKind, [SendableDictionary]) async -> Void = { _, _ in },
        onSent: @escaping @Sendable (QueuedRequestKind, SendableDictionary) -> Void = { _, _ in },
        clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        firstInitPending: @escaping @Sendable () -> Bool = { false },
        serverPause: ServerPause = ServerPause(),
        config: Config = Config()
    ) {
        self.store = store
        self.gate = gate
        self.transport = transport
        self.tokenProvider = tokenProvider
        self.installIdProvider = installIdProvider
        self.enrich = enrich
        self.onResponses = onResponses
        self.onSent = onSent
        self.clock = clock
        self.firstInitPending = firstInitPending
        self.serverPause = serverPause
        self.config = config
        self.sendIntervalMs = config.minIntervalMs
    }

    var isRunning: Bool { loopTask != nil }

    /// Called whenever the loop stops or waits a long time, so a background task can end.
    func setIdleHandler(_ handler: (@Sendable () -> Void)?) {
        idleHandler = handler
    }

    /// Starts the loop, or wakes it from a wait. `resetBackoff` makes every row due now, unless the server asked to wait.
    func kick(resetBackoff: Bool = false) {
        if resetBackoff {
            store.resetBackoff(now: clock())
            resetPending = true
        }
        if loopTask == nil {
            loopTask = Task { await self.run() }
        } else {
            // A kick during a send must still apply after that send schedules its retry.
            wakePending = true
            sleepTask?.cancel()
        }
    }

    /// Resolves when the loop has stopped.
    func waitUntilIdle() async {
        while let task = loopTask { await task.value }
    }

    private func run() async {
        store.purgeExpired(now: clock())
        while !Task.isCancelled {
            if resetPending {
                resetPending = false
                store.resetBackoff(now: clock())
            }
            guard let token = tokenProvider() else { break }
            let installId = await installIdProvider()
            guard let row = nextRow(installId: installId) else {
                if store.count() == 0 { break }
                await sleep(ms: config.gatePollMs)
                continue
            }
            let now = clock()
            if row.createdAt < now - EventQueueStore.ttlMs {
                store.delete(id: row.id)
                continue
            }
            let wait = max(retryWait(row, now: now), (serverPause.until(now: now) ?? now) - now)
            if wait > 0 {
                if wait > config.backgroundWaitMs { idleHandler?() }
                await sleep(ms: wait)
                continue
            }
            let sinceLast = now - lastSendAt
            // Negative after the device clock moved back.
            if sinceLast >= 0 && sinceLast < sendIntervalMs {
                // Pacing is short and ignores kicks, so a burst of calls cannot skip it.
                try? await Task.sleep(nanoseconds: UInt64(sendIntervalMs - sinceLast) * 1_000_000)
                continue
            }
            let events = batch(from: row, now: now, token: token)
            if events.count > 1 {
                await send(events, token: token)
            } else {
                await send(row, installId: installId)
            }
        }
        loopTask = nil
        idleHandler?()
    }

    /// No retry waits longer than twice the limit, so a later time means the device clock moved back and the row is due.
    private func retryWait(_ row: QueuedRequest, now: Int64) -> Int64 {
        let wait = row.nextAttemptAt - now
        return wait <= 2 * config.backoffMaxMs ? wait : 0
    }

    /// Init goes first until the backend has answered it; strict FIFO after that.
    private func nextRow(installId: String) -> QueuedRequest? {
        if gate.isSent(installId: installId) {
            gateWaitStartedAt = nil
            return store.first()
        }
        if let initRow = store.first(kind: QueuedRequestKind.initialize.rawValue) {
            return initRow
        }
        if gate.isOpen(installId: installId) {
            return store.first()
        }
        if firstInitPending() {
            gateWaitStartedAt = nil
            return nil
        }
        let now = clock()
        let started = gateWaitStartedAt ?? now
        gateWaitStartedAt = started
        if now - started >= config.initWaitMs {
            gate.release()
            return store.first()
        }
        return nil
    }

    private func send(_ row: QueuedRequest, installId: String) async {
        lastSendAt = clock()
        sendIntervalMs = config.minIntervalMs
        guard let kind = QueuedRequestKind(rawValue: row.kind),
              var body = savedBody(row),
              let token = tokenProvider() else {
            store.delete(id: row.id)
            return
        }
        // The app moved to another project after this row was picked; it waits until this project is used again.
        if let project = row.project, project != CurrentProject.id(token: token) { return }
        body["token"] = token
        body = finished(body, row: row, kind: kind)

        let outcome: QueueSendOutcome
        var response: SendableDictionary?
        var status = 0
        var retryAfterMs: Int64?
        var authFailures = row.authFailures
        do {
            let result = try await transport(kind.endpoint, body)
            status = result.status
            response = result.json
            retryAfterMs = result.retryAfterMs
            if Self.isRefused(status) { authFailures += 1 }
            outcome = Self.classify(status: status, canRetryAuth: authFailures < config.maxAuthAttempts)
        } catch {
            outcome = Self.classify(error: error)
        }

        switch outcome {
        case .sent:
            onSent(kind, body)
            store.delete(id: row.id)
            batchErrors[row.id] = nil
            if kind == .initialize {
                gate.markSent(installId: (body["install_instance_id"] as? String) ?? installId)
            }
            if let response = response { await onResponses(kind, [response]) }
        case .drop:
            store.delete(id: row.id)
            batchErrors[row.id] = nil
            if kind == .initialize { gate.release() }
        case .retry:
            let attempts = row.attempts + 1
            let now = clock()
            let waitMs = backoffMs(attempts: attempts, firstInit: kind == .initialize && !gate.isSent(installId: installId))
            // The wait is added on top, or every phone would come back in the same second.
            if let asked = retryAfterMs { serverPause.start(now: now, waitMs: asked + waitMs) }
            store.scheduleRetry(id: row.id, attempts: attempts, nextAttemptAt: now + waitMs, authFailures: authFailures)
        }

        #if DEBUG
        print("Linkrunner: queue \(kind.rawValue) status=\(status) outcome=\(outcome)")
        #endif
    }

    private func savedBody(_ row: QueuedRequest) -> SendableDictionary? {
        guard let data = row.payload.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? SendableDictionary
    }

    /// Adds what is only known when the request is sent.
    private func finished(_ saved: SendableDictionary, row: QueuedRequest, kind: QueuedRequestKind) -> SendableDictionary {
        var body = saved
        if kind.hasTime {
            // An older SDK version did not save the time with the call.
            if body["event_timestamp"] == nil { body["event_timestamp"] = WireTime.string(row.createdAt) }
            // Both times are from the phone's clock, so the server can correct a wrong clock.
            body["sent_at"] = WireTime.string(clock())
        }
        return enrich(body, kind.endpoint)
    }

    // MARK: - Batches

    private struct BatchedEvent {
        let row: QueuedRequest
        let body: SendableDictionary
        let installId: String
    }

    /// The events at the front of the queue that can go in one request. Stops at the first row that must go alone.
    private func batch(from first: QueuedRequest, now: Int64, token: String) -> [BatchedEvent] {
        guard !batchRefused, first.kind == QueuedRequestKind.event.rawValue else { return [] }
        let project = CurrentProject.id(token: token)
        var events: [BatchedEvent] = []
        for row in store.leading(kind: first.kind, maxRows: config.maxBatchEvents, maxBytes: config.maxBatchBytes) {
            guard retryWait(row, now: now) <= 0,
                  batchErrors[row.id, default: 0] < config.maxBatchErrors,
                  row.project == nil || row.project == project,
                  let body = savedBody(row), body["event_name"] is String,
                  let installId = body["install_instance_id"] as? String, !installId.isEmpty,
                  installId == events.first?.installId ?? installId else { break }
            events.append(BatchedEvent(row: row, body: finished(body, row: row, kind: .event), installId: installId))
        }
        return events
    }

    /// Uses the token the events were picked for, since the app can move to another project at any moment.
    private func send(_ events: [BatchedEvent], token: String) async {
        guard let installId = events.first?.installId else { return }
        lastSendAt = clock()
        sendIntervalMs = events.count == config.maxBatchEvents ? config.fullBatchIntervalMs : config.minIntervalMs
        let body: SendableDictionary = [
            "token": token,
            "install_instance_id": installId,
            "platform": "IOS",
            "events": events.map { $0.body }
        ]
        let rows = events.map { $0.row }
        let answer: QueueAnswer
        do {
            answer = try await transport(QueuedRequestKind.eventBatchEndpoint, body)
        } catch {
            if Self.classify(error: error) == .retry { retryTogether(rows) } else { sendAlone(rows) }
            return
        }
        #if DEBUG
        print("Linkrunner: queue batch of \(events.count) events status=\(answer.status)")
        #endif

        switch Self.classify(status: answer.status, canRetryAuth: false) {
        case .sent:
            // Not from our server, for example a Wi-Fi login page.
            guard let json = answer.json else { return sendAlone(rows) }
            await finish(events, json: json)
        case .drop:
            batchRefused = true
        case .retry:
            // The other codes say the server is busy, not that an event is bad.
            if ![408, 429, 502, 503, 504].contains(answer.status) {
                for row in rows { batchErrors[row.id, default: 0] += 1 }
            }
            retryTogether(rows, retryAfterMs: answer.retryAfterMs)
        }
    }

    /// Handles each event by its own answer. A reply without results accepts them all.
    private func finish(_ events: [BatchedEvent], json: SendableDictionary) async {
        let results = (json["data"] as? SendableDictionary)?["results"] as? [SendableDictionary]
        var byIndex: [Int: SendableDictionary] = [:]
        for result in results ?? [] {
            if let index = result["index"] as? Int { byIndex[index] = result }
        }
        var done: [Int64] = []
        var responses: [SendableDictionary] = []
        var retry: [QueuedRequest] = []
        for (index, event) in events.enumerated() {
            let status = results == nil ? 200 : byIndex[index]?["status"] as? Int ?? 500
            var row = event.row
            if Self.isRefused(status) { row.authFailures += 1 }
            switch Self.classify(status: status, canRetryAuth: row.authFailures < config.maxAuthAttempts) {
            case .sent:
                onSent(.event, event.body)
                done.append(row.id)
                if let response = byIndex[index] { responses.append(response) }
            case .drop:
                done.append(row.id)
            case .retry:
                retry.append(row)
            }
        }
        store.delete(ids: done)
        for id in done { batchErrors[id] = nil }
        retryTogether(retry)
        if !responses.isEmpty { await onResponses(.event, responses) }
    }

    /// Rows that failed together get the same wait, so they go together again.
    private func retryTogether(_ rows: [QueuedRequest], retryAfterMs: Int64? = nil) {
        guard let attempts = rows.map({ $0.attempts + 1 }).max() else { return }
        let now = clock()
        let waitMs = backoffMs(attempts: attempts, firstInit: false)
        // The wait is added on top, or every phone would come back in the same second.
        if let asked = retryAfterMs { serverPause.start(now: now, waitMs: asked + waitMs) }
        for row in rows {
            store.scheduleRetry(id: row.id, attempts: row.attempts + 1, nextAttemptAt: now + waitMs, authFailures: row.authFailures)
        }
    }

    private func sendAlone(_ rows: [QueuedRequest]) {
        for row in rows { batchErrors[row.id] = config.maxBatchErrors }
    }

    private static func isRefused(_ status: Int) -> Bool { status == 401 || status == 403 }

    static func classify(status: Int, canRetryAuth: Bool) -> QueueSendOutcome {
        switch status {
        case 200..<300: return .sent
        case 401, 403: return canRetryAuth ? .retry : .drop
        case 408, 429, 500..<600: return .retry
        default: return .drop
        }
    }

    static func classify(error: Error) -> QueueSendOutcome {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .badURL, .unsupportedURL: return .drop
            default: return .retry
            }
        }
        return .drop
    }

    private func backoffMs(attempts: Int, firstInit: Bool) -> Int64 {
        Self.backoffMs(attempts: attempts, firstInit: firstInit, config: config)
    }

    /// Anywhere up to a limit that doubles each time, so phones that failed together do not come back together.
    static func backoffMs(attempts: Int, firstInit: Bool, config: Config = Config()) -> Int64 {
        let exponent = min(max(attempts - 1, 0), 20)
        let base = firstInit ? min(config.firstInitBackoffBaseMs, config.backoffBaseMs) : config.backoffBaseMs
        let limit = min(base << Int64(exponent), config.backoffMaxMs)
        return Int64.random(in: min(config.backoffMinMs, limit)...limit)
    }

    private func sleep(ms: Int64) async {
        guard ms > 0 else { return }
        if wakePending {
            wakePending = false
            return
        }
        let task = Task<Void, Never> { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }
        sleepTask = task
        await task.value
        sleepTask = nil
        wakePending = false
    }
}
