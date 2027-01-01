import Foundation
import Darwin

/// A record of the `rclone serve` processes this app started, kept on disk so the next launch can
/// stop the ones a crash or force-quit left behind. Only a process that still looks exactly like
/// the recorded RMount rclone (same config folder) and whose owner app is dead is ever stopped.
public struct ChildRegistry {
    public struct Entry: Codable, Equatable {
        public var pid: Int32
        public var ownerPID: Int32
        /// The temporary folder holding this rclone's config (`.../rmount-rclone-<UUID>`).
        public var configDir: String
        public init(pid: Int32, ownerPID: Int32, configDir: String) {
            self.pid = pid; self.ownerPID = ownerPID; self.configDir = configDir
        }
    }

    public let fileURL: URL
    public init(fileURL: URL) { self.fileURL = fileURL }

    public func load() -> [Entry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    /// Replaces the record with `entries` (an empty list removes the file).
    public func save(_ entries: [Entry]) {
        if entries.isEmpty { try? FileManager.default.removeItem(at: fileURL); return }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// Stops the recorded processes that are still the same RMount rclone and whose owner is gone,
    /// then clears the record. `isAlive` tells whether an owner pid still runs.
    @discardableResult
    public func reapStale(
        processes: [OrphanReaper.ProcessInfo],
        ownPID: Int32 = getpid(),
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 },
        terminate: (Int32) -> Void = { kill($0, SIGTERM) }
    ) -> [Int32] {
        var stopped: [Int32] = []
        for e in load() where e.ownerPID != ownPID && !isAlive(e.ownerPID) {
            guard let p = processes.first(where: { $0.pid == e.pid }),
                  let owned = OrphanReaper.ownedRclone(p),
                  owned.configURL.deletingLastPathComponent().path == e.configDir else { continue }
            terminate(e.pid)
            stopped.append(e.pid)
        }
        save([])
        return stopped
    }

    /// Last resort for a quit that hangs, usable from any thread: SIGTERM the recorded rclone
    /// processes this app owns, wait up to `grace`, then SIGKILL the survivors.
    public func killAll(grace: TimeInterval, ownerPID: Int32 = getpid()) {
        let pids = load().filter { $0.ownerPID == ownerPID }.map(\.pid).filter { $0 > 1 && kill($0, 0) == 0 }
        for p in pids { kill(p, SIGTERM) }
        let end = Date().addingTimeInterval(grace)
        while Date() < end, pids.contains(where: { kill($0, 0) == 0 }) { Thread.sleep(forTimeInterval: 0.05) }
        for p in pids where kill(p, 0) == 0 { kill(p, SIGKILL) }
    }

    /// SIGTERM every running process in `processes`, wait up to `grace` seconds (polling, never
    /// `waitUntilExit` after a kill), then SIGKILL what is left. Returns how many needed SIGKILL.
    @discardableResult
    public static func stopAll(_ processes: [Process], grace: TimeInterval) -> Int {
        for p in processes where p.isRunning { p.terminate() }
        let end = Date().addingTimeInterval(grace)
        while Date() < end, processes.contains(where: { $0.isRunning }) { Thread.sleep(forTimeInterval: 0.02) }
        var killed = 0
        for p in processes where p.isRunning { kill(p.processIdentifier, SIGKILL); killed += 1 }
        return killed
    }
}
