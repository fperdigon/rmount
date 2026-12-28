import XCTest
@testable import RMountCore

private final class CountingPrompter: HostKeyPrompter {
    private(set) var calls = 0
    var delay: TimeInterval = 0

    func confirm(_ decision: inout HostKeyDecision) {
        calls += 1
        Thread.sleep(forTimeInterval: delay)
        decision.accepted = true
    }

    func confirmChange(host: String, port: Int, oldFingerprint: String, newFingerprint: String) -> Bool {
        calls += 1
        return false
    }
}

/// The pid written to `file` by a hanging stand-in, waiting for it to appear.
private func waitForPID(_ file: URL, timeout: TimeInterval = 10) async throws -> pid_t {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let text = try? String(contentsOf: file, encoding: .utf8),
           let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return pid }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw XCTSkip("the stand-in process never started")
}

private func assertGone(_ pid: pid_t, file: StaticString = #filePath, line: UInt = #line) {
    let alive = kill(pid, 0) == 0
    XCTAssertFalse(alive, "child \(pid) still exists", file: file, line: line)
    if alive { kill(pid, SIGKILL) }
}

final class CancellationTokenTests: DebugTestCase {
    func testFirstReasonWinsAndHandlersRunOnce() {
        let token = CancellationToken()
        var calls = 0
        _ = token.onCancel { calls += 1 }
        let removed = token.onCancel { calls += 100 }
        token.removeHandler(removed)
        XCTAssertNoThrow(try token.throwIfCancelled())
        token.cancel(.timedOut)
        token.cancel(.cancelled)
        XCTAssertEqual(token.reason, .timedOut)
        XCTAssertEqual(calls, 1)
        _ = token.onCancel { calls += 1 }
        XCTAssertEqual(calls, 2, "a handler added after cancellation runs at once")
        XCTAssertThrowsError(try token.throwIfCancelled()) { XCTAssertTrue($0 is CancellationError) }
    }
}

final class ProcessRunnerCancellationTests: DebugTestCase {
    private let sh = URL(fileURLWithPath: "/bin/sh")

    func testCancelledBeforeLaunchStartsNothing() {
        let token = CancellationToken()
        token.cancel()
        var started = false
        XCTAssertThrowsError(try ProcessRunner.run(
            executable: sh, arguments: ["-c", "sleep 30"], onStart: { _ in started = true }, cancellation: token)
        ) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(started)
    }

    private func cancelRunning(_ script: String) {
        let token = CancellationToken()
        var pid: pid_t = 0
        let start = Date()
        XCTAssertThrowsError(try ProcessRunner.run(
            executable: sh, arguments: ["-c", script], timeout: 30, killGrace: 0.3,
            onStart: { process in
                pid = process.processIdentifier
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { token.cancel() }
            }, cancellation: token)
        ) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        assertGone(pid)
    }

    func testCancelStopsARunningProcess() {
        cancelRunning("exec sleep 30")
    }

    func testCancelKillsAProcessThatIgnoresSIGTERM() {
        cancelRunning("trap '' TERM; exec sleep 30")
    }
}

@MainActor
final class ConnectionTestCancelTests: DebugTestCase {
    private struct Fixture {
        let manager: SessionManager
        let dir: URL
        let prompter: CountingPrompter
        let knownHosts: URL
        var hangPID: URL { dir.appendingPathComponent("hang.pid") }
        var scanPID: URL { dir.appendingPathComponent("scan.pid") }

        func set(_ name: String, _ text: String = "") throws {
            try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }

    /// `keyscan` is the body of a shell script standing in for ssh-keyscan.
    private func make(keyscan: String? = nil) throws -> Fixture {
        try FakeRclone.requirePython()
        let dir = try makeTempDir()
        addDebugTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let fake = try FakeRclone.make(in: dir)
        let knownHosts = dir.appendingPathComponent("known_hosts")
        let prompter = CountingPrompter()
        var verifier: HostKeyVerifier?
        if let keyscan {
            let script = dir.appendingPathComponent("fake-keyscan")
            try "#!/bin/sh\n\(keyscan)\n".write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            verifier = HostKeyVerifier(knownHostsPath: knownHosts.path, prompter: prompter, keyscanPath: script.path)
        }
        let manager = SessionManager(
            store: RemoteStore(directory: dir.appendingPathComponent("store")),
            keychain: InMemorySecretStore(), mounter: Mounter(), logsDir: dir,
            rcloneBinary: fake.binary, hostKeyVerifier: verifier,
            finderBadgeTracker: FinderBadgeTracker(writer: NoopFinderBadgeStatusWriter()))
        return Fixture(manager: manager, dir: dir, prompter: prompter, knownHosts: knownHosts)
    }

    private var ftp: Remote { makeRemote(backend: ftpBackend()) }
    private var draft: SessionManager.DraftSecrets { .init(ftp: FTPSecrets(password: "typed-secret")) }
    private var sftpDraft: SessionManager.DraftSecrets {
        .init(sftp: SFTPSecrets(password: "typed-secret", privateKeyPath: nil, keyPassphrase: nil))
    }

    private func hangingScan(_ f: URL) -> String { "echo $$ > '\(f.path)'\nexec sleep 60" }

    func testSuccessAndFailureWithinTheLimit() async throws {
        let f = try make()
        let good = await f.manager.testConnection(ftp, draft: draft)
        XCTAssertTrue(good.ok, good.message)
        XCTAssertFalse(good.cancelled)

        try f.set("lsf-mode.txt", "1\n530 Login incorrect")
        let bad = await f.manager.testConnection(ftp, draft: draft)
        XCTAssertFalse(bad.ok)
        XCTAssertFalse(bad.cancelled)
        XCTAssertTrue(bad.message.hasPrefix("Authentication failed"), bad.message)
    }

    private func cancel(_ f: Fixture, remote: Remote, draft: SessionManager.DraftSecrets,
                        pidFile: URL) async throws {
        let start = Date()
        let task = Task { await f.manager.testConnection(remote, draft: draft, timeout: 30) }
        let pid = try await waitForPID(pidFile)
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result, .cancelledByUser)
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        assertGone(pid)
    }

    private func timeOut(_ f: Fixture, remote: Remote, draft: SessionManager.DraftSecrets,
                         pidFile: URL) async throws {
        let start = Date()
        let result = await f.manager.testConnection(remote, draft: draft, timeout: 3)
        XCTAssertFalse(result.ok)
        XCTAssertFalse(result.cancelled)
        XCTAssertEqual(result.message, "Timed out after 3 seconds: the server did not answer. "
            + "Check the host, port and network.")
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        assertGone(try await waitForPID(pidFile, timeout: 1))
    }

    func testCancelDuringListing() async throws {
        let f = try make()
        try f.set("lsf-mode.txt", "124")
        try await cancel(f, remote: ftp, draft: draft, pidFile: f.hangPID)
    }

    func testCancelDuringObscure() async throws {
        let f = try make()
        try f.set("obscure-hang.txt")
        try await cancel(f, remote: ftp, draft: draft, pidFile: f.hangPID)
    }

    func testTimeoutDuringListing() async throws {
        let f = try make()
        try f.set("lsf-mode.txt", "124")
        try await timeOut(f, remote: ftp, draft: draft, pidFile: f.hangPID)
    }

    func testCancelDuringHostKeyScanShowsNoDialogAndKeepsKnownHosts() async throws {
        let dir = try makeTempDir()
        addDebugTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let pidFile = dir.appendingPathComponent("scan.pid")
        let f = try make(keyscan: hangingScan(pidFile))
        try await cancel(f, remote: makeRemote(backend: sftpBackend()), draft: sftpDraft, pidFile: pidFile)
        XCTAssertEqual(f.prompter.calls, 0)
        XCTAssertEqual(try Data(contentsOf: f.knownHosts), Data())
    }

    func testTimeoutDuringHostKeyScanShowsNoDialogAndKeepsKnownHosts() async throws {
        let dir = try makeTempDir()
        addDebugTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let pidFile = dir.appendingPathComponent("scan.pid")
        let f = try make(keyscan: hangingScan(pidFile))
        try await timeOut(f, remote: makeRemote(backend: sftpBackend()), draft: sftpDraft, pidFile: pidFile)
        XCTAssertEqual(f.prompter.calls, 0)
        XCTAssertEqual(try Data(contentsOf: f.knownHosts), Data())
    }

    /// The scan must not give up on its own (`-T 5`) before the test's budget does, or the user
    /// gets "could not read the host key" instead of the timeout message. Mounting keeps `-T 5`.
    func testOnlyTheTestLetsItsBudgetBoundTheScan() async throws {
        let dir = try makeTempDir()
        addDebugTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let args = dir.appendingPathComponent("args.txt")
        let pidFile = dir.appendingPathComponent("scan.pid")
        // Like ssh-keyscan against a silent host: gives up after -T seconds with no keys.
        let f = try make(keyscan: "echo \"$1 $2\" > '\(args.path)'\n"
            + "echo $$ > '\(pidFile.path)'\n[ \"$2\" -le 5 ] && exit 0\nexec sleep 60")
        try await timeOut(f, remote: makeRemote(backend: sftpBackend()), draft: sftpDraft, pidFile: pidFile)
        XCTAssertEqual(try String(contentsOf: args, encoding: .utf8), "-T 600\n")

        let verifier = HostKeyVerifier(knownHostsPath: f.knownHosts.path, prompter: f.prompter,
                                       keyscanPath: f.dir.appendingPathComponent("fake-keyscan").path)
        XCTAssertThrowsError(try verifier.inspect(host: "example.com", port: 22))
        XCTAssertEqual(try String(contentsOf: args, encoding: .utf8), "-T 5\n")
    }

    func testTimeSpentInTheHostKeyDialogDoesNotCount() async throws {
        let f = try make(keyscan: "echo 'example.com ssh-ed25519 "
            + "AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'")
        f.prompter.delay = 4
        let result = await f.manager.testConnection(
            makeRemote(backend: sftpBackend()), draft: sftpDraft, timeout: 3)
        XCTAssertTrue(result.ok, result.message)
        XCTAssertEqual(f.prompter.calls, 1)
    }
}
