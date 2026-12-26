import Foundation

/// Lets one init through per app open. An init from a push or background task waits in memory until the app is on screen.
final class AppOpenGate: @unchecked Sendable {
    struct Request: Equatable, Sendable {
        let token: String
        var disableIdfa = false
        var privacyMode = false
    }

    enum Outcome: Equatable, Sendable {
        case sent
        /// This open already has the same init.
        case alreadySent
        /// Goes out when the app is opened.
        case waiting
        /// Saving failed.
        case failed
    }

    /// Saves the init and returns whether that worked. `startedInBackground` is nil when it was not checked.
    typealias Sender = @Sendable (_ startedInBackground: Bool?) async -> Bool

    /// A normal launch calls `initialize` just before the app becomes active, so a wait this short is not a background start.
    static let launchMs: Int64 = 2_000

    private let readOnScreen: @Sendable () async -> Bool
    private let clock: @Sendable () -> Int64

    // Everything below is guarded by lock.
    private let lock = NSLock()
    private var lastJob: Task<Void, Never>?
    private var openNumber = 0
    private var timesShown = 0
    private var shown = false
    private var startedInBackground: Bool?
    private var sentInOpen: (request: Request, open: Int)?
    private var waiting: (request: Request, sender: Sender)?
    private var waitingSince: Int64?

    init(
        readOnScreen: @escaping @Sendable () async -> Bool,
        clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.readOnScreen = readOnScreen
        self.clock = clock
    }

    var currentOpen: Int { locked { openNumber } }

    func isOnScreen() async -> Bool {
        if locked({ shown }) { return true }
        return await readOnScreen()
    }

    /// A first init after install is sent wherever the app runs.
    func submit(_ request: Request, firstInit: Bool, sender: @escaping Sender) async -> Outcome {
        await inOrder { await self.decide(request, firstInit: firstInit, sender: sender) }
    }

    func onAppShown() {
        let open: Int? = locked {
            shown = true
            timesShown += 1
            guard waiting != nil else { return nil }
            if startedInBackground == nil, let since = waitingSince {
                startedInBackground = clock() - since > Self.launchMs
            }
            return openNumber
        }
        guard let open = open else { return }
        Task {
            await inOrder {
                guard let held = self.locked({ self.waiting }) else { return }
                _ = await self.send(held.request, open: open, flag: self.locked { self.startedInBackground }, sender: held.sender)
            }
        }
    }

    func onAppLeft() {
        locked {
            openNumber += 1
            shown = false
        }
    }

    private func decide(_ request: Request, firstInit: Bool, sender: @escaping Sender) async -> Outcome {
        let (open, shownBefore, isRepeat) = locked {
            (openNumber, timesShown, sentInOpen.map { $0.request == request && $0.open == openNumber } ?? false)
        }
        if isRepeat { return .alreadySent }
        if firstInit { return await send(request, open: open, flag: nil, sender: sender) }

        let onScreen = await isOnScreen()
        let mustWait = locked { () -> Bool in
            // An app shown during the check found nothing waiting, so send now.
            if !onScreen && timesShown == shownBefore {
                waiting = (request, sender)
                waitingSince = waitingSince ?? clock()
                return true
            }
            startedInBackground = startedInBackground ?? false
            return false
        }
        if mustWait { return .waiting }
        return await send(request, open: open, flag: locked { startedInBackground }, sender: sender)
    }

    /// A failed send keeps a waiting init for the next time the app is shown.
    private func send(_ request: Request, open: Int, flag: Bool?, sender: Sender) async -> Outcome {
        guard await sender(flag) else { return .failed }
        locked {
            waiting = nil
            sentInOpen = (request, open)
        }
        return .sent
    }

    /// Runs one job at a time, in call order, and finishes it even when the caller is cancelled.
    private func inOrder<T: Sendable>(_ job: @escaping @Sendable () async -> T) async -> T {
        let task: Task<T, Never> = locked {
            let previous = lastJob
            let task = Task<T, Never> {
                await previous?.value
                return await job()
            }
            lastJob = Task { _ = await task.value }
            return task
        }
        return await task.value
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }
}
