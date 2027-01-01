import Foundation

/// Bounds work that could hang (asking rclone for its upload queue, a stuck unmount) so that
/// quitting never waits on it forever.
public enum TimeLimit {
    /// Runs `work`; returns its value, or `fallback` when it has not finished after `seconds`.
    /// A timed-out `work` is cancelled (and abandoned if it ignores that).
    public static func run<T: Sendable>(
        seconds: TimeInterval, fallback: T, _ work: @escaping @Sendable () async -> T
    ) async -> T {
        await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
            let once = Once()
            let task = Task {
                let value = await work()
                if once.claim() { cont.resume(returning: value) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                if once.claim() {
                    task.cancel()
                    cont.resume(returning: fallback)
                }
            }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
    }

    /// Whether quitting may go ahead: no pending-upload warning, or the user chose to quit anyway.
    /// An aborted dialog (the Quit menu item pressed while it was open) counts as "quit anyway".
    public static func shouldQuit(warning: Bool, userConfirmed: Bool, aborted: Bool) -> Bool {
        !warning || userConfirmed || aborted
    }
}
