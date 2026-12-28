import Foundation

/// Thread-safe "stop now" flag shared by the blocking helpers of one operation. Cancelling wakes
/// whoever is waiting on a child process (`ProcessRunner`), which then stops and reaps it.
public final class CancellationToken: @unchecked Sendable {
    public enum Reason: Equatable { case cancelled, timedOut }

    private let lock = NSLock()
    private var storedReason: Reason?
    private var handlers: [UUID: () -> Void] = [:]

    public init() {}

    /// Why the operation was stopped (the first reason wins), nil while it may still run.
    public var reason: Reason? { lock.withLock { storedReason } }
    public var isCancelled: Bool { reason != nil }

    public func cancel(_ reason: Reason = .cancelled) {
        let toCall: [() -> Void] = lock.withLock {
            guard storedReason == nil else { return [] }
            storedReason = reason
            defer { handlers = [:] }
            return Array(handlers.values)
        }
        toCall.forEach { $0() }
    }

    public func throwIfCancelled() throws {
        if isCancelled { throw CancellationError() }
    }

    /// Calls `handler` once on cancellation, immediately if that already happened.
    /// Pass the returned id to `removeHandler` when the work is over.
    func onCancel(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        let now: Bool = lock.withLock {
            if storedReason != nil { return true }
            handlers[id] = handler
            return false
        }
        if now { handler() }
        return id
    }

    func removeHandler(_ id: UUID) { lock.withLock { handlers[id] = nil } }
}

/// One time limit shared by several blocking steps. Only the time spent inside `offMain` counts,
/// so waiting for the user (host-key dialog, Keychain unlock prompt) between steps is free.
final class TimeBudget: @unchecked Sendable {
    let token = CancellationToken()
    private let lock = NSLock()
    private var remaining: TimeInterval

    init(seconds: TimeInterval) { remaining = seconds }

    /// Runs blocking `work` off the main thread; cancels `token` with `.timedOut` when the
    /// budget runs out.
    func offMain<T>(_ work: @escaping (CancellationToken) throws -> T) async throws -> T {
        try token.throwIfCancelled()
        return try await SessionManager.offMain { [self] in
            let left = lock.withLock { remaining }
            if left <= 0 { token.cancel(.timedOut) }
            try token.throwIfCancelled()
            let timer = DispatchWorkItem { [token] in token.cancel(.timedOut) }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + left, execute: timer)
            let start = DispatchTime.now().uptimeNanoseconds
            defer {
                timer.cancel()
                let spent = TimeInterval(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
                lock.withLock { remaining = max(0, remaining - spent) }
            }
            return try work(token)
        }
    }
}
