import XCTest
import Combine
@testable import RMountCore

final class FakeMounter: Mounter {
    private let lock = NSLock()
    private var _failMount = false
    private var _webdavMounts: [(port: Int, baseurl: String)] = []
    private var _nfsMounts: [(port: Int, mountpoint: String)] = []
    private var _unmounted: [String] = []
    private var _forced: [Bool] = []
    private var _busy = false
    private var _reconciled: [String] = []
    private var _entered = false
    private let gate = DispatchSemaphore(value: 0)
    private var _gated = false

    /// Makes mountWebDAV block (off the main thread) until `releaseMount()`.
    var gateMount: Bool {
        get { lock.withLock { _gated } }
        set { lock.withLock { _gated = newValue } }
    }
    var enteredMount: Bool { lock.withLock { _entered } }
    func releaseMount() { gate.signal() }

    var failMount: Bool {
        get { lock.withLock { _failMount } }
        set { lock.withLock { _failMount = newValue } }
    }
    var webdavMounts: [(port: Int, baseurl: String)] { lock.withLock { _webdavMounts } }
    var nfsMounts: [(port: Int, mountpoint: String)] { lock.withLock { _nfsMounts } }
    var unmounted: [String] { lock.withLock { _unmounted } }
    var forced: [Bool] { lock.withLock { _forced } }
    /// When set, a non-forced unmount throws `.busy` like a volume with open files.
    var busy: Bool {
        get { lock.withLock { _busy } }
        set { lock.withLock { _busy = newValue } }
    }
    var reconciled: [String] { lock.withLock { _reconciled } }

    override func mountWebDAV(host: String, port: Int, baseurl: String, user: String, password: String) throws -> String {
        if failMount { throw Mounter.MountError.netFSFailed(status: 1) }
        if gateMount {
            lock.withLock { _entered = true }
            gate.wait()
        }
        lock.withLock { _webdavMounts.append((port, baseurl)) }
        return "/Volumes/fake\(baseurl)"
    }

    override func mountNFS(host: String, port: Int, exportPath: String, name: String, mountpoint: String) throws {
        if failMount { throw Mounter.MountError.mountFailed(stderr: "x", exitCode: 1) }
        lock.withLock { _nfsMounts.append((port, mountpoint)) }
    }

    override func resolveMountpoint(name: String) throws -> String { "/Volumes/\(name)" }

    /// When true, `reserveMountpoint` is the real one (under the `mountBase` given to the init).
    var realMountpoints = false
    override func reserveMountpoint(name: String, owner: UUID) throws -> String {
        realMountpoints ? try super.reserveMountpoint(name: name, owner: owner) : "/Volumes/\(name)"
    }

    private var _unmountedPorts: [Int?] = []
    /// Ports passed to `unmountOwn`, in order.
    var unmountedPorts: [Int?] { lock.withLock { _unmountedPorts } }
    /// Makes `unmountOwn` throw (a mount that cannot be removed).
    var failUnmount = false
    override func unmountOwn(mountpoint: String, port: Int?, force: Bool) throws {
        lock.withLock { _unmountedPorts.append(port) }
        if failUnmount { throw Mounter.MountError.unmountFailed(stderr: "x", exitCode: 1) }
        try unmount(mountpoint: mountpoint, force: force)
    }

    override func reconcileLeftoverNFSMounts() -> [String] { [] }
    override func reconcileOrphanedRclone() -> OrphanReaper.Report { OrphanReaper.Report() }

    /// Seconds each `unmount` blocks (simulates a slow or hung diskutil).
    var unmountDelay: TimeInterval = 0

    override func unmount(mountpoint: String, force: Bool = false) throws {
        if unmountDelay > 0 { Thread.sleep(forTimeInterval: unmountDelay) }
        if busy && !force { throw Mounter.MountError.busy(mountpoint: mountpoint) }
        lock.withLock { _unmounted.append(mountpoint); _forced.append(force) }
    }

    @discardableResult
    override func reconcileStaleMount(volumeName: String) -> Bool {
        lock.withLock { _reconciled.append(volumeName) }
        return false
    }
}

@MainActor
final class SessionManagerTests: DebugTestCase {
    private struct Fixture {
        let manager: SessionManager
        let mounter: FakeMounter
        let keychain: SecretStore
        let store: RemoteStore
        let rclone: FakeRclone
        let dir: URL
    }

    private func makeFixture(controlClient: RcloneControlClient? = nil,
                             finderProgressFactory: FinderProgressFactory? = nil,
                             finderBadgeTracker: FinderBadgeTracker? = nil,
                             preferences: UserPreferences? = nil,
                             legacyCacheRoot: URL? = nil) throws -> Fixture {
        try FakeRclone.requirePython()
        let dir = try makeTempDir()
        let rclone = try FakeRclone.make(in: dir)
        let keychain = InMemorySecretStore()
        let store = RemoteStore(directory: dir)
        let mounter = FakeMounter()
        let manager = SessionManager(
            store: store, keychain: keychain, mounter: mounter,
            logsDir: dir.appendingPathComponent("logs"),
            legacyCacheRoot: legacyCacheRoot ?? dir.appendingPathComponent("no-legacy-cache"),
            rcloneBinary: rclone.binary,
            preferences: preferences ?? UserPreferences(),
            finderProgressFactory: finderProgressFactory ?? SessionFinderProgressFactory(),
            finderBadgeTracker: finderBadgeTracker ?? FinderBadgeTracker(writer: SessionFinderBadgeWriter()),
            controlClient: { spawned in
                controlClient ?? URLSessionRcloneControlClient(port: spawned.rcPort, user: spawned.rcUser, password: spawned.rcPassword)
            }
        )
        addDebugTeardownBlock { @MainActor in
            TestDebug.log("teardown main-actor body start")
            defer { TestDebug.log("teardown main-actor body finish") }
            manager.shutdownAll()
            for s in manager.sessions { try? await manager.delete(s.id) }
            try? FileManager.default.removeItem(at: dir)
        }
        manager.allowMissingHostKeyVerifier = true
        return Fixture(manager: manager, mounter: mounter, keychain: keychain, store: store, rclone: rclone, dir: dir)
    }

    /// Runs an async throwing block and returns the error it threw, if any.
    private func thrownError(_ block: () async throws -> Void) async -> Error? {
        do { try await block(); return nil } catch { return error }
    }

    private let pw = SFTPSecrets(password: "pw", privateKeyPath: nil, keyPassphrase: nil)

    // MARK: - CRUD

    func testReloadWithEmptyStore() throws {
        let f = try makeFixture()
        try f.manager.reload()
        XCTAssertTrue(f.manager.sessions.isEmpty)
    }

    func testAddPersistsRemoteAndSecrets() throws {
        let f = try makeFixture()
        let r = makeRemote(backend: sftpBackend())
        try f.manager.add(r, sftpSecrets: SFTPSecrets(password: "pw", privateKeyPath: "/k", keyPassphrase: "pp"))

        XCTAssertEqual(f.manager.sessions.map(\.id), [r.id])
        XCTAssertEqual(try f.store.load(), [r])
        XCTAssertEqual(try f.keychain.get(remoteID: r.id, kind: .password), "pw")
        XCTAssertEqual(try f.keychain.get(remoteID: r.id, kind: .keyPassphrase), "pp")
        XCTAssertEqual(try f.keychain.get(remoteID: r.id, kind: .privateKey), "/k")
    }

    func testAddAndUpdateRejectBadNames() throws {
        let f = try makeFixture()
        for name in ["", "..", "a/b", "x\ny"] {
            XCTAssertThrowsError(try f.manager.add(makeRemote(name: name, backend: sftpBackend()), sftpSecrets: pw), name)
        }
        XCTAssertTrue(f.manager.sessions.isEmpty)
        var r = makeRemote(backend: sftpBackend())
        try f.manager.add(r, sftpSecrets: pw)
        r.name = "../evil"
        XCTAssertThrowsError(try f.manager.update(r))
        XCTAssertEqual(f.manager.sessions.first?.remote.name, "test-remote")
    }

    func testSFTPMountWithoutHostKeyVerifierFails() async throws {
        let f = try makeFixture()
        f.manager.allowMissingHostKeyVerifier = false
        let r = makeRemote(backend: sftpBackend())
        try f.manager.add(r, sftpSecrets: pw)
        let err = await thrownError { try await f.manager.mount(remoteID: r.id) }
        XCTAssertEqual(err as? HostKeyError, .verifierUnavailable)
        XCTAssertTrue(f.mounter.webdavMounts.isEmpty)
    }

    func testAddStoresS3AndFTPSecrets() throws {
        let f = try makeFixture()
        let s3 = makeRemote(name: "s3r", backend: s3Backend())
        let ftp = makeRemote(name: "ftpr", backend: ftpBackend())
        try f.manager.add(s3, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
        try f.manager.add(ftp, ftpSecrets: FTPSecrets(password: "ftppw"))

        XCTAssertEqual(try f.keychain.get(remoteID: s3.id, kind: .s3AccessKeyID), "AK")
        XCTAssertEqual(try f.keychain.get(remoteID: s3.id, kind: .s3SecretAccessKey), "SK")
        XCTAssertEqual(try f.keychain.get(remoteID: ftp.id, kind: .password), "ftppw")
        XCTAssertEqual(f.manager.sessions.count, 2)
    }

    func testReloadKeepsExistingSessionInstances() throws {
        let f = try makeFixture()
        try f.manager.add(makeRemote(backend: sftpBackend()), sftpSecrets: pw)
        let before = f.manager.sessions[0]
        try f.manager.reload()
        XCTAssertTrue(f.manager.sessions[0] === before)
    }

    func testStatusChangeRepublishesSessions() throws {
        let f = try makeFixture()
        try f.manager.add(makeRemote(backend: sftpBackend()), sftpSecrets: pw)
        var emissions = 0
        let cancel = f.manager.$sessions.sink { _ in emissions += 1 }
        defer { cancel.cancel() }
        let initial = emissions
        f.manager.sessions[0].transition(to: .starting)
        XCTAssertGreaterThan(emissions, initial)
    }

    func testUpdateBlankSecretKeepsExistingAndNonBlankOverwrites() throws {
        let f = try makeFixture()
        var r = makeRemote(backend: sftpBackend())
        try f.manager.add(r, sftpSecrets: SFTPSecrets(password: "old", privateKeyPath: nil, keyPassphrase: nil))

        r.name = "renamed"
        try f.manager.update(r, sftpSecrets: SFTPSecrets(password: "", privateKeyPath: "", keyPassphrase: ""))
        XCTAssertEqual(try f.keychain.get(remoteID: r.id, kind: .password), "old")
        XCTAssertEqual(try f.store.load().first?.name, "renamed")
        XCTAssertEqual(f.manager.sessions.first?.remote.name, "renamed")

        try f.manager.update(r, sftpSecrets: SFTPSecrets(password: "new", privateKeyPath: "/p", keyPassphrase: "pp"))
        XCTAssertEqual(try f.keychain.get(remoteID: r.id, kind: .password), "new")
        XCTAssertEqual(try f.keychain.get(remoteID: r.id, kind: .privateKey), "/p")
        XCTAssertEqual(try f.keychain.get(remoteID: r.id, kind: .keyPassphrase), "pp")
    }

    func testUpdateS3AndFTPSecrets() throws {
        let f = try makeFixture()
        let s3 = makeRemote(name: "s3r", backend: s3Backend())
        let ftp = makeRemote(name: "ftpr", backend: ftpBackend())
        try f.manager.add(s3, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
        try f.manager.add(ftp, ftpSecrets: FTPSecrets(password: "one"))

        try f.manager.update(s3, s3Secrets: S3Secrets(accessKeyID: "", secretAccessKey: "SK2"))
        XCTAssertEqual(try f.keychain.get(remoteID: s3.id, kind: .s3AccessKeyID), "AK")
        XCTAssertEqual(try f.keychain.get(remoteID: s3.id, kind: .s3SecretAccessKey), "SK2")

        try f.manager.update(ftp, ftpSecrets: FTPSecrets(password: ""))
        XCTAssertEqual(try f.keychain.get(remoteID: ftp.id, kind: .password), "one")
        try f.manager.update(ftp, ftpSecrets: FTPSecrets(password: "two"))
        XCTAssertEqual(try f.keychain.get(remoteID: ftp.id, kind: .password), "two")
    }

    func testUpdateUnknownRemoteThrows() throws {
        let f = try makeFixture()
        XCTAssertThrowsError(try f.manager.update(makeRemote(backend: sftpBackend())))
    }

    func testDeleteRemovesRemoteAndSecrets() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: sftpBackend())
        try f.manager.add(r, sftpSecrets: pw)
        try await f.manager.delete(r.id)
        XCTAssertTrue(f.manager.sessions.isEmpty)
        XCTAssertTrue(try f.store.load().isEmpty)
        XCTAssertNil(try f.keychain.get(remoteID: r.id, kind: .password))
    }

    func testBackoffDelaySchedule() {
        XCTAssertEqual(SessionManager.backoffDelay(attempt: 0), 0)
        XCTAssertEqual(SessionManager.backoffDelay(attempt: 1), 1)
        XCTAssertEqual(SessionManager.backoffDelay(attempt: 2), 5)
        XCTAssertEqual(SessionManager.backoffDelay(attempt: 3), 30)
        XCTAssertEqual(SessionManager.backoffDelay(attempt: 4), 300)
        XCTAssertEqual(SessionManager.backoffDelay(attempt: 99), 300)
    }

    func testLogURL() throws {
        let f = try makeFixture()
        let id = UUID()
        XCTAssertEqual(f.manager.logURL(for: id).lastPathComponent, "\(id.uuidString).log")
    }

    func testUnknownIDsAreNoOps() async throws {
        let f = try makeFixture()
        let m = await thrownError { try await f.manager.mount(remoteID: UUID()) }
        let u = await thrownError { try await f.manager.unmount(remoteID: UUID()) }
        XCTAssertNil(m)
        XCTAssertNil(u)
    }

    // MARK: - Mount flows

    func testMountSFTPPasswordWebDAVThenUnmount() async throws {
        let f = try makeFixture()
        let r = makeRemote(name: "my server", backend: sftpBackend())
        try f.manager.add(r, sftpSecrets: pw)

        try await f.manager.mount(remoteID: r.id)

        let session = try XCTUnwrap(f.manager.sessions.first)
        XCTAssertEqual(session.status, .mounted(at: "/Volumes/fake/my server"))
        XCTAssertEqual(f.mounter.webdavMounts.first?.baseurl, "/my server")
        let lines = f.rclone.recordedLines()
        XCTAssertEqual(Array(lines.prefix(3)), ["serve", "webdav", "r:/data"])
        XCTAssertTrue(lines.contains("ENV:RCLONE_CONFIG_R_PASS=OBS-pw"), "password must be passed obscured via env")
        let proc = try XCTUnwrap(session.rcloneProcess)

        try await f.manager.unmount(remoteID: r.id)
        XCTAssertEqual(session.status, .idle)
        XCTAssertNil(session.mountpoint)
        XCTAssertNil(session.rcloneProcess)
        XCTAssertEqual(f.mounter.unmounted, ["/Volumes/fake/my server"])
        proc.debugWaitUntilExit()
        XCTAssertFalse(proc.isRunning)
    }

    func testMountRetriesWithFreshPortWhenRcloneCannotBind() async throws {
        let f = try makeFixture()
        let r = makeRemote(name: "racy", backend: sftpBackend())
        try f.manager.add(r, sftpSecrets: pw)
        try "1".write(to: f.dir.appendingPathComponent("bind-fail-once.txt"), atomically: true, encoding: .utf8)

        try await f.manager.mount(remoteID: r.id)

        let session = try XCTUnwrap(f.manager.sessions.first)
        XCTAssertEqual(session.status, .mounted(at: "/Volumes/fake/racy"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.dir.appendingPathComponent("bind-fail-once.txt").path))
        try await f.manager.unmount(remoteID: r.id)
    }

    func testIsBindFailureReadsLog() throws {
        let dir = try makeTempDir()
        let log = dir.appendingPathComponent("l.log")
        XCTAssertFalse(SessionManager.isBindFailure(logFile: log))
        try "listen tcp 127.0.0.1:5: bind: Address already in use\n".write(to: log, atomically: true, encoding: .utf8)
        XCTAssertTrue(SessionManager.isBindFailure(logFile: log))
        try "some other error".write(to: log, atomically: true, encoding: .utf8)
        XCTAssertFalse(SessionManager.isBindFailure(logFile: log))
    }

    func testListeningPIDsReportsTheListener() throws {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(sock) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        XCTAssertEqual(listen(sock, 1), 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
        let port = Int(UInt16(bigEndian: addr.sin_port))
        XCTAssertEqual(SessionManager.listeningPIDs(port: port), [getpid()])
    }

    func testMountS3PassesSecretViaEnvAndBuildsRemotePath() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend(prefix: "dir"))
        try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))

        try await f.manager.mount(remoteID: r.id)

        let lines = f.rclone.recordedLines()
        XCTAssertEqual(lines[2], "r:bkt/dir")
        XCTAssertTrue(lines.contains("ENV:RCLONE_CONFIG_R_SECRET_ACCESS_KEY=SK"))
        try await f.manager.unmount(remoteID: r.id)
    }

    func testMountS3WithoutPrefixUsesBucketOnly() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend(prefix: ""))
        try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
        try await f.manager.mount(remoteID: r.id)
        XCTAssertEqual(f.rclone.recordedLines()[2], "r:bkt")
        try await f.manager.unmount(remoteID: r.id)
    }

    func testMountS3MissingCredentialsFails() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend())
        try f.manager.add(r)

        let error = await thrownError { try await f.manager.mount(remoteID: r.id) }
        XCTAssertEqual(error as? RcloneConfigError, .missingS3Credentials)
        guard case .failed = f.manager.sessions[0].status else {
            return XCTFail("expected failed status, got \(f.manager.sessions[0].status)")
        }
    }

    func testMountFTPMissingPasswordFails() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: ftpBackend())
        try f.manager.add(r)
        let error = await thrownError { try await f.manager.mount(remoteID: r.id) }
        XCTAssertEqual(error as? RcloneConfigError, .missingFTPPassword)
    }

    func testMountFTPObscuresPassword() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: ftpBackend())
        try f.manager.add(r, ftpSecrets: FTPSecrets(password: "ftppw"))
        try await f.manager.mount(remoteID: r.id)
        XCTAssertTrue(f.rclone.recordedLines().contains("ENV:RCLONE_CONFIG_R_PASS=OBS-ftppw"))
        try await f.manager.unmount(remoteID: r.id)
    }

    // MARK: - Generic rclone backend (WebDAV)

    func testAddAndUpdateStoreGenericOptionSecrets() throws {
        let f = try makeFixture()
        let r = makeRemote(backend: webdavBackend())
        try f.manager.add(r, optionSecrets: ["pass": "apppw"])
        XCTAssertEqual(try f.keychain.get(remoteID: r.id, kind: .option("pass")), "apppw")

        try f.manager.update(r, optionSecrets: ["pass": ""])
        XCTAssertEqual(try f.keychain.get(remoteID: r.id, kind: .option("pass")), "apppw", "blank keeps existing")
        try f.manager.update(r, optionSecrets: ["pass": "newpw"])
        XCTAssertEqual(try f.keychain.get(remoteID: r.id, kind: .option("pass")), "newpw")
    }

    func testDeleteRemovesGenericAndS3Secrets() async throws {
        let f = try makeFixture()
        let w = makeRemote(name: "webr", backend: webdavBackend())
        let s3 = makeRemote(name: "s3r", backend: s3Backend())
        try f.manager.add(w, optionSecrets: ["pass": "pw"])
        try f.manager.add(s3, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
        try await f.manager.delete(w.id)
        try await f.manager.delete(s3.id)
        XCTAssertNil(try f.keychain.get(remoteID: w.id, kind: .option("pass")))
        XCTAssertNil(try f.keychain.get(remoteID: s3.id, kind: .s3AccessKeyID))
        XCTAssertNil(try f.keychain.get(remoteID: s3.id, kind: .s3SecretAccessKey))
    }

    func testMountWebDAVBackendObscuresPasswordAndServesRemotePath() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: webdavBackend(remotePath: "docs"))
        try f.manager.add(r, optionSecrets: ["pass": "apppw"])
        try await f.manager.mount(remoteID: r.id)

        let lines = f.rclone.recordedLines()
        XCTAssertTrue(lines.contains("ENV:RCLONE_CONFIG_R_PASS=OBS-apppw"))
        XCTAssertTrue(lines.contains("r:docs"))
        try await f.manager.unmount(remoteID: r.id)
    }

    func testMountWebDAVBackendMissingSecretFails() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: webdavBackend())
        try f.manager.add(r)
        let error = await thrownError { try await f.manager.mount(remoteID: r.id) }
        XCTAssertEqual(error as? RcloneConfigError, .missingSecret("pass"))
        if case .failed = f.manager.sessions[0].status {} else { XCTFail("expected failed status") }
    }

    // MARK: - OAuth backend (Google Drive)

    func testMountDriveSendsTokenUnobscuredAndSkipsOptionalSecret() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: driveBackend())
        try f.manager.add(r, optionSecrets: ["token": "TOKENJSON", "client_secret": ""])
        try await f.manager.mount(remoteID: r.id)
        let lines = f.rclone.recordedLines()
        XCTAssertTrue(lines.contains("ENV:RCLONE_CONFIG_R_TOKEN=TOKENJSON"), "token is not obscured")
        XCTAssertFalse(lines.contains { $0.hasPrefix("ENV:RCLONE_CONFIG_R_CLIENT_SECRET") })
        try await f.manager.unmount(remoteID: r.id)
    }

    func testRefreshedTokenIsWrittenBackToKeychainOnUnmount() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: driveBackend())
        try f.manager.add(r, optionSecrets: ["token": "OLD"])
        // Fake rclone appends this to its config while serving, like a real token refresh.
        try "NEWTOKEN".write(to: f.dir.appendingPathComponent("refresh-token.txt"), atomically: true, encoding: .utf8)

        try await f.manager.mount(remoteID: r.id)
        let configURL = try XCTUnwrap(f.manager.sessions[0].rcloneConfigURL)
        XCTAssertEqual(try f.keychain.get(remoteID: r.id, kind: .option("token")), "OLD", "not persisted until unmount")
        try await f.manager.unmount(remoteID: r.id)

        XCTAssertEqual(try f.keychain.get(remoteID: r.id, kind: .option("token")), "NEWTOKEN")
        XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path), "temp config removed")
    }

    func testUnchangedTokenIsLeftAloneAndNonRefreshableOptionsAreIgnored() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: webdavBackend())
        try f.manager.add(r, optionSecrets: ["pass": "apppw"])
        try "NEWTOKEN".write(to: f.dir.appendingPathComponent("refresh-token.txt"), atomically: true, encoding: .utf8)
        try await f.manager.mount(remoteID: r.id)
        try await f.manager.unmount(remoteID: r.id)
        XCTAssertEqual(try f.keychain.get(remoteID: r.id, kind: .option("pass")), "apppw")
        XCTAssertNil(try f.keychain.get(remoteID: r.id, kind: .option("token")))
    }

    // MARK: - Mount options and Test connection

    func testMountPassesReadOnlyAndBandwidthLimit() async throws {
        let f = try makeFixture()
        var r = makeRemote(backend: ftpBackend())
        r.readOnly = true
        r.bandwidthLimit = "10M:1M"
        try f.manager.add(r, ftpSecrets: FTPSecrets(password: "pw"))
        try await f.manager.mount(remoteID: r.id)
        let lines = f.rclone.recordedLines()
        XCTAssertTrue(lines.contains("--read-only"))
        let i = try XCTUnwrap(lines.firstIndex(of: "--bwlimit"))
        XCTAssertEqual(lines[i + 1], "10M:1M")
        try await f.manager.unmount(remoteID: r.id)
    }

    func testMountGivesEachRemoteItsOwnCacheDir() async throws {
        let f = try makeFixture()
        let a = makeRemote(backend: ftpBackend())
        try f.manager.add(a, ftpSecrets: FTPSecrets(password: "pw"))
        try await f.manager.mount(remoteID: a.id)
        let lines = f.rclone.recordedLines()
        let i = try XCTUnwrap(lines.firstIndex(of: "--cache-dir"))
        XCTAssertEqual(lines[i + 1], f.manager.cacheDir(for: a.id).path)
        XCTAssertEqual(f.manager.cacheDir(for: a.id).lastPathComponent, a.id.uuidString)
        XCTAssertEqual(f.manager.cacheDir(for: a.id).deletingLastPathComponent().lastPathComponent, "cache")
        XCTAssertNotEqual(f.manager.cacheDir(for: a.id), f.manager.cacheDir(for: UUID()))
        try await f.manager.unmount(remoteID: a.id)
    }

    func testDeleteRemovesCacheDirWhenNothingPending() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: sftpBackend())
        try f.manager.add(r, sftpSecrets: pw)
        let dir = f.manager.cacheDir(for: r.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try await f.manager.delete(r.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    func testDeleteKeepsCacheDirWhenUploadsPending() async throws {
        let client = SessionControlClient()
        let f = try makeFixture(controlClient: client)
        let r = makeRemote(backend: sftpBackend())
        try f.manager.add(r, sftpSecrets: pw)
        let dir = f.manager.cacheDir(for: r.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        f.manager.startUploadMonitor(remoteID: r.id, client: client)
        try await waitForUploads { f.manager.uploadStatus[r.id]?.queuedCount == 1 }
        try await f.manager.delete(r.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
    }

    private func legacyCache(withEntry: Bool) throws -> URL {
        let root = try makeTempDir().appendingPathComponent("legacy")
        let vfs = root.appendingPathComponent("vfs/r/pub", isDirectory: true)
        try FileManager.default.createDirectory(at: vfs, withIntermediateDirectories: true)
        if withEntry { try Data("dirty".utf8).write(to: vfs.appendingPathComponent("file.bin")) }
        return root
    }

    func testLegacyCacheEntriesKeepOldCacheUntilQueueEmpty() async throws {
        let legacy = try legacyCache(withEntry: true)
        let client = SessionControlClient()
        let f = try makeFixture(controlClient: client, legacyCacheRoot: legacy)
        var r = makeRemote(backend: ftpBackend())
        r.cacheMigrated = false
        try f.manager.add(r, ftpSecrets: FTPSecrets(password: "pw"))
        try await f.manager.mount(remoteID: r.id)
        XCTAssertFalse(f.rclone.recordedLines().contains("--cache-dir"))
        // Pending upload: stays on the legacy cache.
        try await waitForUploads { f.manager.uploadStatus[r.id]?.queuedCount == 1 }
        XCTAssertFalse(try f.store.load()[0].cacheMigrated)
        // Queue drains: flagged for the next mount; the old cache is untouched.
        await client.drain()
        await f.manager.refreshUploadStatus()
        try await waitForUploads { (try? f.store.load()[0].cacheMigrated) == true }
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("vfs/r/pub/file.bin").path))
        try await f.manager.unmount(remoteID: r.id)
        try await f.manager.mount(remoteID: r.id)
        XCTAssertTrue(f.rclone.recordedLines().contains("--cache-dir"))
        try await f.manager.unmount(remoteID: r.id)
    }

    func testNoLegacyEntriesUsesOwnCacheDirAtOnce() async throws {
        let f = try makeFixture(legacyCacheRoot: try legacyCache(withEntry: false))
        var r = makeRemote(backend: ftpBackend())
        r.cacheMigrated = false
        try f.manager.add(r, ftpSecrets: FTPSecrets(password: "pw"))
        try await f.manager.mount(remoteID: r.id)
        XCTAssertTrue(f.rclone.recordedLines().contains("--cache-dir"))
        XCTAssertTrue(try f.store.load()[0].cacheMigrated)
        try await f.manager.unmount(remoteID: r.id)
    }

    func testLegacyCacheMatchingRules() throws {
        let root = try legacyCache(withEntry: false)
        let fm = FileManager.default
        XCTAssertFalse(LegacyVFSCache.hasEntries(root: root, remotePath: "/home/x"))
        try fm.createDirectory(at: root.appendingPathComponent("vfsMeta/r{abc12}/home/x"), withIntermediateDirectories: true)
        try Data("m".utf8).write(to: root.appendingPathComponent("vfsMeta/r{abc12}/home/x/a"))
        XCTAssertTrue(LegacyVFSCache.hasEntries(root: root, remotePath: "/home/x"))
        XCTAssertFalse(LegacyVFSCache.hasEntries(root: root, remotePath: "other/place"))
        // Unusual characters cannot be matched safely: any content counts.
        XCTAssertTrue(LegacyVFSCache.hasEntries(root: root, remotePath: "caf\u{e9}/x"))
        XCTAssertFalse(LegacyVFSCache.hasEntries(root: root.appendingPathComponent("missing"), remotePath: ""))
    }

    func testRemoteDecodesMissingCacheMigratedAsFalse() throws {
        let r = makeRemote(backend: sftpBackend())
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as? [String: Any])
        XCTAssertEqual(obj["cacheMigrated"] as? Bool, true)
        obj["cacheMigrated"] = nil
        let old = try JSONDecoder().decode(Remote.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertFalse(old.cacheMigrated)
    }

    func testMountWithoutOptionsHasNoReadOnlyOrBwlimit() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: ftpBackend(), proto: .nfs)
        try f.manager.add(r, ftpSecrets: FTPSecrets(password: "pw"))
        try await f.manager.mount(remoteID: r.id)
        let lines = f.rclone.recordedLines()
        XCTAssertFalse(lines.contains("--read-only"))
        XCTAssertFalse(lines.contains("--bwlimit"))
        try await f.manager.unmount(remoteID: r.id)
    }

    func testConnectionUsesUnsavedFormSecretsAndStoresNothing() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: ftpBackend())          // never added
        let result = await f.manager.testConnection(r, draft: .init(ftp: FTPSecrets(password: "typed")))
        XCTAssertEqual(result, .success("Connected — 2 items found"))
        let lines = f.rclone.recordedLines()
        XCTAssertEqual(lines.first, "lsf")
        XCTAssertTrue(lines.contains("ENV:RCLONE_CONFIG_R_PASS=OBS-typed"))
        XCTAssertTrue(f.manager.sessions.isEmpty)
        XCTAssertNil(try f.keychain.get(remoteID: r.id, kind: .password))
    }

    func testConnectionFallsBackToSavedSecretWhenFormIsBlank() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: ftpBackend())
        try f.manager.add(r, ftpSecrets: FTPSecrets(password: "saved"))
        let result = await f.manager.testConnection(r, draft: .init(ftp: FTPSecrets(password: "")))
        XCTAssertTrue(result.ok)
        XCTAssertTrue(f.rclone.recordedLines().contains("ENV:RCLONE_CONFIG_R_PASS=OBS-saved"))
    }

    func testConnectionWithoutAnySecretExplainsWhatIsMissing() async throws {
        let f = try makeFixture()
        let result = await f.manager.testConnection(makeRemote(backend: ftpBackend()))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.message, "No password is saved for this remote.")
        let drive = await f.manager.testConnection(makeRemote(backend: driveBackend()))
        XCTAssertTrue(drive.message.contains("\"token\""), drive.message)
    }

    func testConnectionForS3UsesBucketAndPrefixAsPath() async throws {
        let f = try makeFixture()
        let result = await f.manager.testConnection(
            makeRemote(backend: s3Backend(prefix: "pre")),
            draft: .init(s3: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK")))
        XCTAssertTrue(result.ok)
        let lines = f.rclone.recordedLines()
        XCTAssertEqual(Array(lines.prefix(2)), ["lsf", "r:bkt/pre"])
        XCTAssertTrue(lines.contains("ENV:RCLONE_CONFIG_R_SECRET_ACCESS_KEY=SK"))
    }

    func testConnectionWithGeneratedKeyCleansUpTheTemporaryKey() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: sftpBackend(auth: .generatedKey))
        let result = await f.manager.testConnection(
            r, draft: .init(sftp: SFTPSecrets(password: nil, privateKeyPath: "PEMDATA", keyPassphrase: nil)))
        XCTAssertTrue(result.ok)
        let keyPath = FileManager.default.temporaryDirectory.appendingPathComponent(TempNaming.keyName(remoteID: r.id)).path
        XCTAssertFalse(FileManager.default.fileExists(atPath: keyPath))
    }

    func testMountNFSUsesResolvedMountpoint() async throws {
        let f = try makeFixture()
        let r = makeRemote(name: "nfsbox", backend: sftpBackend(), proto: .nfs)
        try f.manager.add(r, sftpSecrets: pw)

        try await f.manager.mount(remoteID: r.id)

        XCTAssertEqual(f.manager.sessions[0].status, .mounted(at: "/Volumes/nfsbox"))
        XCTAssertEqual(f.mounter.nfsMounts.first?.mountpoint, "/Volumes/nfsbox")
        XCTAssertEqual(f.rclone.recordedLines()[1], "nfs")
        try await f.manager.unmount(remoteID: r.id)
    }

    func testMountKeyFileAuthUsesStoredPath() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: sftpBackend(auth: .keyFile))
        try f.manager.add(r, sftpSecrets: SFTPSecrets(password: nil, privateKeyPath: "/keys/id", keyPassphrase: nil))
        try await f.manager.mount(remoteID: r.id)
        XCTAssertEqual(f.manager.sessions[0].status, .mounted(at: "/Volumes/fake/test-remote"))
        try await f.manager.unmount(remoteID: r.id)
    }

    func testGeneratedKeyIsWrittenWith0600AndRemovedOnUnmount() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: sftpBackend(auth: .generatedKey))
        try f.manager.add(r, sftpSecrets: SFTPSecrets(password: nil, privateKeyPath: "PEM-DATA", keyPassphrase: nil))

        try await f.manager.mount(remoteID: r.id)
        let keyURL = try XCTUnwrap(f.manager.sessions[0].ephemeralKeyURL)
        XCTAssertEqual(try String(contentsOf: keyURL, encoding: .utf8), "PEM-DATA")
        let perms = try FileManager.default.attributesOfItem(atPath: keyURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)

        try await f.manager.unmount(remoteID: r.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: keyURL.path))
    }

    func testMountFailureMarksFailedAndCleansEphemeralKey() async throws {
        let f = try makeFixture()
        f.mounter.failMount = true
        let r = makeRemote(backend: sftpBackend(auth: .generatedKey))
        try f.manager.add(r, sftpSecrets: SFTPSecrets(password: nil, privateKeyPath: "PEM", keyPassphrase: nil))

        let error = await thrownError { try await f.manager.mount(remoteID: r.id) }
        XCTAssertNotNil(error)
        guard case .failed = f.manager.sessions[0].status else {
            return XCTFail("expected failed status")
        }
        let keyPath = FileManager.default.temporaryDirectory.appendingPathComponent(TempNaming.keyName(remoteID: r.id)).path
        XCTAssertFalse(FileManager.default.fileExists(atPath: keyPath))
    }

    func testShutdownAllUnmountsMountedSessions() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend())
        try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
        try await f.manager.mount(remoteID: r.id)

        f.manager.shutdownAll()

        XCTAssertEqual(f.manager.sessions[0].status, .idle)
        XCTAssertEqual(f.mounter.unmounted.count, 1)
    }

    func testShutdownAllReturnsWithinDeadlineWhenUnmountHangs() async throws {
        let f = try makeFixture()
        let a = makeRemote(name: "a", backend: s3Backend(prefix: "a"))
        let b = makeRemote(name: "b", backend: s3Backend(prefix: "b"))
        for r in [a, b] {
            try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
            try await f.manager.mount(remoteID: r.id)
        }
        f.mounter.unmountDelay = 4

        let start = Date()
        f.manager.shutdownAll(deadline: 0.5)

        // Parallel and bounded: two 4 s unmounts must not take 8 s, nor even 4 s.
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5)
    }

    func testShutdownAllUnmountsInParallel() async throws {
        let f = try makeFixture()
        for i in 0..<3 {
            let r = makeRemote(name: "r\(i)", backend: s3Backend(prefix: "p\(i)"))
            try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
            try await f.manager.mount(remoteID: r.id)
        }
        f.mounter.unmountDelay = 0.6

        let start = Date()
        f.manager.shutdownAll(deadline: 5)

        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
        XCTAssertEqual(f.mounter.unmounted.count, 3)
        XCTAssertTrue(f.manager.sessions.allSatisfy { $0.status == .idle })
    }

    func testDeleteDoesNotBlockTheMainActor() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend())
        try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
        try await f.manager.mount(remoteID: r.id)
        f.mounter.unmountDelay = 1.0

        var maxGap: TimeInterval = 0
        var last = Date()
        var running = true
        let heartbeat = Task { @MainActor in
            while running {
                let now = Date()
                maxGap = max(maxGap, now.timeIntervalSince(last))
                last = now
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        try await f.manager.delete(r.id)
        running = false
        await heartbeat.value

        XCTAssertLessThan(maxGap, 0.5, "main actor was blocked while deleting")
        XCTAssertEqual(f.mounter.unmounted.count, 1)
        XCTAssertTrue(f.manager.sessions.isEmpty)
    }

    func testBusyUnmountThrowsAndKeepsSessionMountedThenForceSucceeds() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend())
        try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
        try await f.manager.mount(remoteID: r.id)
        f.mounter.busy = true

        let err = await thrownError { try await f.manager.unmount(remoteID: r.id) }
        guard case .busy? = err as? Mounter.MountError else { return XCTFail("expected busy, got \(String(describing: err))") }
        if case .mounted = f.manager.sessions[0].status {} else { XCTFail("still mounted expected") }
        XCTAssertTrue(f.mounter.unmounted.isEmpty, "a plain unmount must not force")

        try await f.manager.unmount(remoteID: r.id, force: true)
        XCTAssertEqual(f.manager.sessions[0].status, .idle)
        XCTAssertEqual(f.mounter.forced, [true])
    }

    func testQuitForcesUnmountEvenWhenBusy() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend())
        try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
        try await f.manager.mount(remoteID: r.id)
        f.mounter.busy = true

        f.manager.shutdownAll()

        XCTAssertEqual(f.manager.sessions[0].status, .idle)
        XCTAssertEqual(f.mounter.forced, [true])
    }

    func testDeleteMountedRemoteUnmountsFirst() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend())
        try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
        try await f.manager.mount(remoteID: r.id)

        try await f.manager.delete(r.id)

        XCTAssertEqual(f.mounter.unmounted.count, 1)
        XCTAssertTrue(f.manager.sessions.isEmpty)
    }

    // MARK: - Cancelling a mount that is starting

    /// Starts a mount whose NetFS call is parked, and waits until it is parked.
    private func startGatedMount(_ f: Fixture, _ r: Remote) async throws -> Task<Void, Error> {
        f.mounter.gateMount = true
        let task = Task { @MainActor in try await f.manager.mount(remoteID: r.id) }
        for _ in 0..<200 where !f.mounter.enteredMount { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(f.mounter.enteredMount, "mount never reached NetFS")
        return task
    }

    func testDeleteDuringStartStopsRcloneAndUnmounts() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend())
        try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
        let task = try await startGatedMount(f, r)
        let proc = try XCTUnwrap(f.manager.mountAttempts[r.id]?.process)
        XCTAssertTrue(f.manager.isMountInFlight(remoteID: r.id))

        try await f.manager.delete(r.id)
        f.mounter.releaseMount()
        try await task.value

        XCTAssertTrue(f.manager.sessions.isEmpty)
        XCTAssertFalse(f.manager.isMountInFlight(remoteID: r.id))
        XCTAssertEqual(f.mounter.unmounted.count, 1, "the volume mounted after the delete must be unmounted")
        proc.debugWaitUntilExit()
        XCTAssertFalse(proc.isRunning)
    }

    func testQuitDuringStartStopsRcloneAndLeavesNothingMounted() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend())
        try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
        let task = try await startGatedMount(f, r)
        let proc = try XCTUnwrap(f.manager.mountAttempts[r.id]?.process)

        f.manager.shutdownAll()
        proc.debugWaitUntilExit()
        XCTAssertFalse(proc.isRunning, "rclone must be stopped at quit even though NetFS is still running")
        f.mounter.releaseMount()
        try await task.value

        XCTAssertEqual(f.manager.sessions[0].status, .idle)
        XCTAssertNil(f.manager.sessions[0].rcloneProcess)
        XCTAssertEqual(f.mounter.unmounted.count, 1)
    }

    func testCancelMountReturnsToIdle() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend())
        try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
        let task = try await startGatedMount(f, r)

        f.manager.cancelMount(remoteID: r.id)
        f.mounter.releaseMount()
        try await task.value

        XCTAssertEqual(f.manager.sessions[0].status, .idle)
        XCTAssertEqual(f.mounter.unmounted.count, 1)
        XCTAssertFalse(f.manager.isMountInFlight(remoteID: r.id))
        f.manager.cancelMount(remoteID: r.id)    // no attempt: no-op
    }

    func testRcloneExitBeforeMountCompletesFailsTheMount() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend())
        try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
        let task = try await startGatedMount(f, r)
        let proc = try XCTUnwrap(f.manager.mountAttempts[r.id]?.process)

        proc.terminate()
        proc.debugWaitUntilExit()
        f.mounter.releaseMount()
        let error = await thrownError { try await task.value }

        XCTAssertNotNil(error)
        guard case .failed(let reason) = f.manager.sessions[0].status else {
            return XCTFail("expected failed status, got \(f.manager.sessions[0].status)")
        }
        XCTAssertTrue(reason.contains("exited before the mount completed"), reason)
        XCTAssertNil(f.manager.sessions[0].rcloneProcess)
        XCTAssertEqual(f.mounter.unmounted.count, 1, "the half-made mount must be removed")
    }

    // MARK: - Auto-mount

    func testPermanentAuthFailureClassification() {
        for reason in ["invalid_grant", "INVALID_GRANT: revoked", "couldn't fetch token: denied",
                       "Cannot Fetch Token", "OAuth TOKEN EXPIRED yesterday"] {
            XCTAssertTrue(SessionManager.isPermanentAuthFailure(reason), reason)
        }
        for reason in ["", "connection refused", "permission denied", "token refresh succeeded", "timeout"] {
            XCTAssertFalse(SessionManager.isPermanentAuthFailure(reason), reason)
        }
    }

    func testAutoMountPermanentAuthFailureStopsRetrying() async throws {
        let hint = "Sign-in expired. Edit the remote and sign in again."
        for log in ["couldn't fetch token: invalid_grant", "invalid_grant\n" + hint] {
            let f = try makeFixture()
            let r = makeRemote(backend: s3Backend(), autoMount: true)
            try f.manager.add(r, s3Secrets: S3Secrets(accessKeyID: "AK", secretAccessKey: "SK"))
            // rclone starts, writes its reason to the log and exits (a stale log from an earlier
            // run is deliberately ignored, so the failure has to come from a real spawn).
            try log.write(to: f.dir.appendingPathComponent("serve-fail.txt"), atomically: true, encoding: .utf8)
            let failed = expectation(description: "sign-in failure with recovery hint")
            let retried = expectation(description: "no second attempt")
            retried.isInverted = true
            var starts = 0
            var reported = false
            let cancel = f.manager.sessions[0].$status.sink { status in
                if case .starting = status {
                    starts += 1
                    if starts > 1 { retried.fulfill() }
                }
                if case .failed(let reason) = status, reason.hasSuffix(hint), !reported {
                    reported = true
                    failed.fulfill()
                }
            }
            defer { cancel.cancel() }
            f.manager.autoMountAll()
            await fulfillment(of: [failed], timeout: 10)
            await fulfillment(of: [retried], timeout: 1.5)
            guard case .failed(let reason) = f.manager.sessions[0].status else {
                return XCTFail("expected permanent sign-in failure")
            }
            XCTAssertTrue(reason.contains("invalid_grant"))
            XCTAssertEqual(reason.components(separatedBy: hint).count - 1, 1)
            XCTAssertEqual(starts, 1)
        }
    }

    func testAutoMountTransientFailureRetries() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend(), autoMount: true)
        try f.manager.add(r)
        try "connection refused".write(to: f.manager.logURL(for: r.id), atomically: true, encoding: .utf8)
        let retried = expectation(description: "transient failure retried")
        var starts = 0
        let cancel = f.manager.sessions[0].$status.sink { status in
            if case .starting = status {
                starts += 1
                if starts == 2 { retried.fulfill() }
            }
        }
        defer { cancel.cancel() }
        f.manager.autoMountAll()
        await fulfillment(of: [retried], timeout: 10)
        f.manager.shutdownAll()
    }

    func testAutoMountAllReconcilesAndMountsAutoMountRemotes() async throws {
        let f = try makeFixture()
        let auto = makeRemote(name: "auto", backend: s3Backend(prefix: "a"), autoMount: true)
        let manual = makeRemote(name: "manual", backend: s3Backend(prefix: "m"), autoMount: false)
        let secrets = S3Secrets(accessKeyID: "AK", secretAccessKey: "SK")
        try f.manager.add(auto, s3Secrets: secrets)
        try f.manager.add(manual, s3Secrets: secrets)

        f.manager.autoMountAll()

        // autoMountAll reconciles stale mounts and mounts off the main thread, so wait for the result.
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if case .mounted = f.manager.sessions[0].status, f.mounter.reconciled.count >= 2 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(Set(f.mounter.reconciled), ["auto", "manual"])
        XCTAssertEqual(f.manager.sessions[0].status, .mounted(at: "/Volumes/fake/auto"))
        XCTAssertEqual(f.manager.sessions[1].status, .idle)
    }

    func testAutoMountFailureSchedulesRetryThatShutdownCancels() async throws {
        let f = try makeFixture()
        let r = makeRemote(backend: s3Backend(), autoMount: true)
        try f.manager.add(r)   // no credentials -> every attempt fails

        f.manager.autoMountAll()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if case .failed = f.manager.sessions[0].status { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard case .failed = f.manager.sessions[0].status else {
            return XCTFail("expected failed status after first attempt")
        }
        f.manager.shutdownAll()
    }
}

private actor SessionControlClient: RcloneControlClient {
    var queue = VFSQueue(queue: [.init(name: "pending", size: 42)])
    var calls = 0
    var blockNext = false
    var stats = RcloneStats()
    var statsFail = false
    var waiting: CheckedContinuation<Void, Never>?
    func vfsQueue() async throws -> VFSQueue {
        calls += 1
        let result = queue
        if blockNext {
            blockNext = false
            await withCheckedContinuation { waiting = $0 }
        }
        return result
    }
    func coreStats() async throws -> RcloneStats {
        if statsFail { throw URLError(.cannotConnectToHost) }
        return stats
    }
    func setStats(_ value: RcloneStats) { stats = value }
    func failStats() { statsFail = true }
    func setQueue(_ value: VFSQueue) { queue = value }
    func delayNext() { blockNext = true }
    func release() { blockNext = false; waiting?.resume(); waiting = nil }
    func drain() { queue = VFSQueue() }
}

extension SessionManagerTests {
    private func waitForUploads(_ condition: @escaping @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for upload telemetry")
        throw URLError(.timedOut)
    }

    func testRefreshingSeveralRemotesUsesTheirCurrentClients() async throws {
        let clients = [SessionControlClient(), SessionControlClient()]
        let f = try makeFixture()
        let remotes = [makeRemote(name: "first", backend: sftpBackend()),
                       makeRemote(name: "second", backend: .sftp(SFTPConfig(host: "example.com", port: 22, user: "alice", remotePath: "/two", authKind: .password)))]
        for (remote, client) in zip(remotes, clients) {
            try f.manager.add(remote)
            f.manager.startUploadMonitor(remoteID: remote.id, client: client)
        }
        try await waitForUploads { remotes.allSatisfy { f.manager.uploadStatus[$0.id]?.queuedCount == 1 } }
        for client in clients {
            await client.drain()
            await client.delayNext()
        }
        let refresh = Task { await f.manager.refreshUploadStatus() }
        try await waitForUploads {
            for client in clients { if await client.waiting != nil { return true } }
            return false
        }
        for remote in remotes {
            f.manager.startUploadMonitor(remoteID: remote.id, client: SessionControlClient())
        }
        try await waitForUploads { remotes.allSatisfy { f.manager.uploadStatus[$0.id]?.queuedCount == 1 } }
        for client in clients { await client.release() }
        await refresh.value
        for remote in remotes {
            XCTAssertEqual(f.manager.uploadStatus[remote.id]?.queuedCount, 1)
            try await f.manager.unmount(remoteID: remote.id)
        }
    }

    func testRefreshFromPreviousMountCannotOverwriteNewQueue() async throws {
        let oldClient = SessionControlClient()
        let newClient = SessionControlClient()
        let f = try makeFixture(controlClient: oldClient)
        let remote = makeRemote(backend: sftpBackend())
        try f.manager.add(remote)
        f.manager.startUploadMonitor(remoteID: remote.id, client: oldClient)
        try await waitForUploads { f.manager.uploadStatus[remote.id]?.queuedCount == 1 }
        await oldClient.drain()
        await oldClient.delayNext()
        let refresh = Task { await f.manager.refreshUploadStatus() }
        try await waitForUploads { await oldClient.waiting != nil }
        f.manager.startUploadMonitor(remoteID: remote.id, client: newClient)
        try await waitForUploads { f.manager.uploadStatus[remote.id]?.queuedCount == 1 }
        await oldClient.release()
        await refresh.value
        XCTAssertEqual(f.manager.uploadStatus[remote.id]?.queuedCount, 1)
        try await f.manager.unmount(remoteID: remote.id)
    }

    func testUploadMonitorLifecycleWithoutLaunchingProcess() async throws {
        let client = SessionControlClient()
        let f = try makeFixture(controlClient: client)
        let remote = makeRemote(backend: sftpBackend())
        try f.manager.add(remote)
        let session = f.manager.sessions[0]
        session.mountpoint = f.dir.appendingPathComponent("fake-mount").path
        session.transition(to: .mounted(at: session.mountpoint!))
        f.manager.startUploadMonitor(remoteID: remote.id, client: client)
        try await waitForUploads { f.manager.uploadStatus[remote.id]?.queuedCount == 1 }
        XCTAssertEqual(f.manager.uploadStatus[remote.id]?.queuedCount, 1)
        XCTAssertEqual(f.manager.pendingUploads().map(\.remoteName), [remote.name])
        await client.drain()
        await f.manager.refreshUploadStatus()
        XCTAssertTrue(f.manager.pendingUploads().isEmpty)
        try await f.manager.unmount(remoteID: remote.id)
        XCTAssertNil(f.manager.uploadStatus[remote.id])
        let stopped = await client.calls
        await f.manager.refreshUploadStatus(remoteID: remote.id)
        let final = await client.calls
        XCTAssertEqual(stopped, final)
    }

    func testUploadPollingStartsOnMountRefreshesAndStopsOnUnmount() async throws {
        let client = SessionControlClient()
        let f = try makeFixture(controlClient: client)
        let remote = makeRemote(backend: sftpBackend())
        try f.manager.add(remote, sftpSecrets: pw)
        XCTAssertTrue(f.manager.uploadStatus.isEmpty)
        try await f.manager.mount(remoteID: remote.id)
        try await waitForUploads { f.manager.uploadStatus[remote.id]?.queuedCount == 1 }
        XCTAssertEqual(f.manager.uploadStatus[remote.id]?.queuedCount, 1)
        XCTAssertEqual(f.manager.pendingUploads().map(\.remoteName), [remote.name])
        await client.drain()
        await f.manager.refreshUploadStatus(remoteID: remote.id)
        XCTAssertTrue(f.manager.pendingUploads().isEmpty)
        XCTAssertEqual(f.manager.uploadStatus[remote.id], UploadStatus())
        try await f.manager.unmount(remoteID: remote.id)
        XCTAssertNil(f.manager.uploadStatus[remote.id])
        let stopped = await client.calls
        await f.manager.refreshUploadStatus()
        let final = await client.calls
        XCTAssertEqual(stopped, final)
    }

    func testRefreshPublishesTransferProgressAndStatsFailures() async throws {
        let client = SessionControlClient()
        let f = try makeFixture(controlClient: client)
        let remote = makeRemote(backend: sftpBackend())
        try f.manager.add(remote)
        await client.setQueue(VFSQueue(queue: [.init(name: "folder/upload.bin", size: 100, uploading: true)]))
        await client.setStats(RcloneStats(transferring: [.init(name: "folder/upload.bin", bytes: 40,
                                                               size: 100, speed: 10, eta: 6)]))
        f.manager.startUploadMonitor(remoteID: remote.id, client: client)
        try await waitForUploads { f.manager.uploadStatus[remote.id]?.transfers.first?.bytesDone == 40 }
        XCTAssertEqual(f.manager.uploadStatus[remote.id]?.summary.bytesLeft, 60)
        await client.setStats(RcloneStats(transferring: [.init(name: "folder/upload.bin", bytes: 100, size: 100)]))
        await f.manager.refreshUploadStatus(remoteID: remote.id)
        XCTAssertEqual(f.manager.uploadStatus[remote.id]?.transfers.first?.state, .finishing)
        XCTAssertFalse(f.manager.pendingUploads().isEmpty)
        await client.failStats()
        await f.manager.refreshUploadStatus(remoteID: remote.id)
        await f.manager.refreshUploadStatus(remoteID: remote.id)
        XCTAssertEqual(f.manager.uploadStatus[remote.id]?.isStale, true)
        XCTAssertEqual(f.manager.uploadStatus[remote.id]?.queuedCount, 1)
        XCTAssertNil(f.manager.uploadStatus[remote.id]?.transfers.first?.bytesDone)
        try await f.manager.unmount(remoteID: remote.id)
    }

    func testRemovedRemoteIgnoresInFlightRefresh() async throws {
        let client = SessionControlClient()
        let f = try makeFixture(controlClient: client)
        let remote = makeRemote(backend: sftpBackend())
        try f.manager.add(remote)
        f.manager.startUploadMonitor(remoteID: remote.id, client: client)
        try await waitForUploads { f.manager.uploadStatus[remote.id]?.queuedCount == 1 }
        await client.delayNext()
        let refresh = Task { await f.manager.refreshUploadStatus(remoteID: remote.id) }
        try await waitForUploads { await client.waiting != nil }
        try await f.manager.delete(remote.id)
        await client.release()
        await refresh.value
        XCTAssertNil(f.manager.uploadStatus[remote.id])
        XCTAssertTrue(f.manager.pendingUploads().isEmpty)
    }

    func testConcurrentExplicitRefreshesShareOneQueueSnapshot() async throws {
        let client = SessionControlClient()
        let f = try makeFixture(controlClient: client)
        let remote = makeRemote(backend: sftpBackend())
        try f.manager.add(remote)
        f.manager.startUploadMonitor(remoteID: remote.id, client: client)
        try await waitForUploads { f.manager.uploadStatus[remote.id]?.queuedCount == 1 }
        await client.drain()
        await client.delayNext()
        let first = Task { await f.manager.refreshUploadStatus(remoteID: remote.id) }
        try await waitForUploads { await client.waiting != nil }
        let blockedCalls = await client.calls
        var secondStarted = false
        let second = Task {
            secondStarted = true
            await f.manager.refreshUploadStatus(remoteID: remote.id)
        }
        try await waitForUploads { secondStarted }
        await client.release()
        await first.value
        await second.value
        let completedCalls = await client.calls
        XCTAssertEqual(completedCalls, blockedCalls)
        XCTAssertTrue(f.manager.pendingUploads().isEmpty)
        try await f.manager.unmount(remoteID: remote.id)
    }

}

@MainActor
private final class SessionFinderProgressFactory: FinderProgressFactory {
    final class Handle: FinderProgressHandle {
        var completed: Int64 = 0
        var finishCount = 0
        func update(completed: Int64, total: Int64) { self.completed = completed }
        func finish() { finishCount += 1 }
    }
    var urls: [URL] = []
    var handles: [Handle] = []
    func makeHandle(for fileURL: URL, total: Int64) -> FinderProgressHandle {
        let handle = Handle()
        urls.append(fileURL)
        handles.append(handle)
        return handle
    }
}

extension SessionManagerTests {
    private func finderPreferences() -> UserPreferences {
        let name = "rmount.finder-session-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return UserPreferences(defaults: defaults)
    }

    func testFinderProgressFollowsMonitorAndClearsOnUnmount() async throws {
        let client = SessionControlClient()
        let factory = SessionFinderProgressFactory()
        let f = try makeFixture(controlClient: client, finderProgressFactory: factory,
                                preferences: finderPreferences())
        let remote = makeRemote(backend: sftpBackend())
        try f.manager.add(remote)
        let session = f.manager.sessions[0]
        session.mountpoint = f.dir.appendingPathComponent("mount space").path
        f.manager.startUploadMonitor(remoteID: remote.id, client: client)
        try await waitForUploads { factory.handles.count == 1 }
        XCTAssertEqual(factory.urls, [URL(fileURLWithPath: session.mountpoint!).appendingPathComponent("pending")])
        XCTAssertEqual(factory.handles[0].completed, 0)
        await client.setQueue(VFSQueue(queue: [.init(name: "pending", size: 42, uploading: true)]))
        await client.setStats(RcloneStats(transferring: [.init(name: "pending", bytes: 17, size: 42)]))
        await f.manager.refreshUploadStatus(remoteID: remote.id)
        XCTAssertEqual(factory.handles[0].completed, 17)
        try await f.manager.unmount(remoteID: remote.id)
        XCTAssertEqual(factory.handles[0].finishCount, 1)
    }

    func testFinderProgressIgnoresCallbackFromStoppedMonitor() async throws {
        let oldClient = SessionControlClient()
        let newClient = SessionControlClient()
        await newClient.setQueue(VFSQueue(queue: [.init(name: "new", size: 100)]))
        let factory = SessionFinderProgressFactory()
        let f = try makeFixture(finderProgressFactory: factory, preferences: finderPreferences())
        let remote = makeRemote(backend: sftpBackend())
        try f.manager.add(remote)
        f.manager.sessions[0].mountpoint = "/Volumes/test"
        f.manager.startUploadMonitor(remoteID: remote.id, client: oldClient)
        try await waitForUploads { factory.handles.count == 1 }
        await oldClient.setQueue(VFSQueue(queue: [.init(name: "obsolete", size: 100)]))
        await oldClient.delayNext()
        let refresh = Task { await f.manager.refreshUploadStatus(remoteID: remote.id) }
        try await waitForUploads { await oldClient.waiting != nil }
        f.manager.startUploadMonitor(remoteID: remote.id, client: newClient)
        try await waitForUploads { factory.handles.count == 2 }
        await oldClient.release()
        await refresh.value
        XCTAssertEqual(factory.urls.map(\.lastPathComponent), ["pending", "new"])
        XCTAssertEqual(factory.handles[0].finishCount, 1)
        XCTAssertEqual(factory.handles[1].finishCount, 0)
    }

    func testFinderPreferenceImmediatelyClearsAndRepublishesCurrentTransfers() async throws {
        let preferences = finderPreferences()
        let client = SessionControlClient()
        let factory = SessionFinderProgressFactory()
        let f = try makeFixture(finderProgressFactory: factory, preferences: preferences)
        let remote = makeRemote(backend: sftpBackend())
        try f.manager.add(remote)
        f.manager.sessions[0].mountpoint = "/Volumes/test"
        f.manager.startUploadMonitor(remoteID: remote.id, client: client)
        try await waitForUploads { factory.handles.count == 1 }
        preferences.showFinderUploadProgress = false
        XCTAssertEqual(factory.handles[0].finishCount, 1)
        await f.manager.refreshUploadStatus(remoteID: remote.id)
        XCTAssertEqual(factory.handles.count, 1)
        preferences.showFinderUploadProgress = true
        XCTAssertEqual(factory.handles.count, 2)
        // Background writes also marshal publication changes onto the main actor.
        await Task.detached { preferences.showFinderUploadProgress = false }.value
        try await waitForUploads { factory.handles[1].finishCount == 1 }
    }

    func testShutdownStopsFinderProgressAndDiscardsInflightCallback() async throws {
        let client = SessionControlClient()
        let factory = SessionFinderProgressFactory()
        let f = try makeFixture(finderProgressFactory: factory, preferences: finderPreferences())
        let remote = makeRemote(backend: sftpBackend())
        try f.manager.add(remote)
        // An idle session can still have a monitor during teardown; shutdown must
        // invalidate it even though it is not in the mounted-session loop.
        f.manager.sessions[0].mountpoint = "/Volumes/test"
        f.manager.startUploadMonitor(remoteID: remote.id, client: client)
        try await waitForUploads { factory.handles.count == 1 }
        await client.setQueue(VFSQueue(queue: [.init(name: "late", size: 100)]))
        await client.delayNext()
        let refresh = Task { await f.manager.refreshUploadStatus(remoteID: remote.id) }
        try await waitForUploads { await client.waiting != nil }
        f.manager.shutdownAll()
        XCTAssertEqual(factory.handles[0].finishCount, 1)
        await client.release()
        await refresh.value
        XCTAssertEqual(factory.handles.count, 1)
        XCTAssertNil(f.manager.uploadStatus[remote.id])
    }
}


@MainActor
private final class SessionFinderBadgeWriter: FinderBadgeStatusWriting {
    var snapshots: [FinderBadgeSnapshot] = []
    var flushes: [FinderBadgeSnapshot] = []
    func write(_ snapshot: FinderBadgeSnapshot) { snapshots.append(snapshot) }
    func flush(_ snapshot: FinderBadgeSnapshot) {
        snapshots.append(snapshot)
        flushes.append(snapshot)
    }
}

extension SessionManagerTests {
    func testFinderBadgesFollowStatusRootsAndUnmount() async throws {
        let writer = SessionFinderBadgeWriter()
        let tracker = FinderBadgeTracker(writer: writer)
        let f = try makeFixture(finderBadgeTracker: tracker, preferences: finderPreferences())
        let remotes = [makeRemote(name: "one", backend: sftpBackend()),
                       makeRemote(name: "two", backend: .sftp(SFTPConfig(host: "example.com", port: 22, user: "alice", remotePath: "/two", authKind: .password)))]
        let clients = [SessionControlClient(), SessionControlClient()]
        for (remote, client) in zip(remotes, clients) {
            try f.manager.add(remote)
            let mountpoint = f.dir.appendingPathComponent(remote.name).path
            f.manager.sessions.first { $0.id == remote.id }!.mountpoint = mountpoint
            f.manager.startUploadMonitor(remoteID: remote.id, client: client)
            // The root is registered before the asynchronous first queue response.
            XCTAssertTrue(tracker.snapshot.roots.contains(mountpoint))
        }
        try await waitForUploads { tracker.snapshot.items.count == 2 }
        XCTAssertEqual(Set(tracker.snapshot.items.map(\.path)),
                       Set(remotes.map { f.dir.appendingPathComponent($0.name).appendingPathComponent("pending").path }))
        try await f.manager.unmount(remoteID: remotes[0].id)
        XCTAssertEqual(tracker.snapshot.roots, [f.dir.appendingPathComponent("two").path])
        XCTAssertEqual(tracker.snapshot.items.count, 1)
        try await f.manager.delete(remotes[1].id)
        XCTAssertTrue(tracker.snapshot.roots.isEmpty)
        XCTAssertTrue(tracker.snapshot.items.isEmpty)
    }

    func testFinderBadgesPreferenceClearsAndRepublishesMountedRoots() async throws {
        let writer = SessionFinderBadgeWriter()
        let tracker = FinderBadgeTracker(writer: writer)
        let preferences = finderPreferences()
        let f = try makeFixture(finderBadgeTracker: tracker, preferences: preferences)
        let remote = makeRemote(backend: sftpBackend())
        try f.manager.add(remote)
        f.manager.sessions[0].mountpoint = "/Volumes/test"
        let client = SessionControlClient()
        f.manager.startUploadMonitor(remoteID: remote.id, client: client)
        try await waitForUploads { tracker.snapshot.items.count == 1 }
        preferences.showFinderBadges = false
        XCTAssertTrue(tracker.snapshot.roots.isEmpty)
        XCTAssertTrue(tracker.snapshot.items.isEmpty)
        await f.manager.refreshUploadStatus()
        XCTAssertTrue(tracker.snapshot.items.isEmpty)
        preferences.showFinderBadges = true
        XCTAssertEqual(tracker.snapshot.roots, ["/Volumes/test"])
        XCTAssertEqual(tracker.snapshot.items.count, 1)
        await Task.detached { preferences.showFinderBadges = false }.value
        try await waitForUploads { tracker.snapshot.roots.isEmpty }
        // An empty queue must still publish its mounted root when badges are enabled.
        await client.drain()
        await f.manager.refreshUploadStatus()
        preferences.showFinderBadges = true
        XCTAssertEqual(tracker.snapshot.roots, ["/Volumes/test"])
        XCTAssertTrue(tracker.snapshot.items.isEmpty)
    }

    func testFinderBadgesHonorDisabledPreferenceAtInitialization() async throws {
        let writer = SessionFinderBadgeWriter()
        let tracker = FinderBadgeTracker(writer: writer)
        let preferences = finderPreferences()
        preferences.showFinderBadges = false
        let f = try makeFixture(finderBadgeTracker: tracker, preferences: preferences)
        let remote = makeRemote(backend: sftpBackend())
        try f.manager.add(remote)
        f.manager.sessions[0].mountpoint = "/Volumes/test"
        f.manager.startUploadMonitor(remoteID: remote.id, client: SessionControlClient())
        try await waitForUploads { f.manager.uploadStatus[remote.id] != nil }
        XCTAssertFalse(tracker.isEnabled)
        XCTAssertTrue(tracker.snapshot.roots.isEmpty)
        XCTAssertTrue(tracker.snapshot.items.isEmpty)
        preferences.showFinderBadges = true
        XCTAssertEqual(tracker.snapshot.roots, ["/Volumes/test"])
        XCTAssertEqual(tracker.snapshot.items.count, 1)
    }

    func testFinderBadgesShutdownFlushesEmptySnapshotAndRejectsOldCallback() async throws {
        let writer = SessionFinderBadgeWriter()
        let tracker = FinderBadgeTracker(writer: writer)
        let f = try makeFixture(finderBadgeTracker: tracker, preferences: finderPreferences())
        let remote = makeRemote(backend: sftpBackend())
        try f.manager.add(remote)
        f.manager.sessions[0].mountpoint = "/Volumes/test"
        let client = SessionControlClient()
        f.manager.startUploadMonitor(remoteID: remote.id, client: client)
        try await waitForUploads { tracker.snapshot.items.count == 1 }
        await client.setQueue(VFSQueue(queue: [.init(name: "late", size: 42)]))
        await client.delayNext()
        let refresh = Task { await f.manager.refreshUploadStatus() }
        try await waitForUploads { await client.waiting != nil }
        f.manager.shutdownAll()
        XCTAssertFalse(writer.flushes.isEmpty)
        XCTAssertTrue(writer.flushes.last!.roots.isEmpty)
        XCTAssertTrue(writer.flushes.last!.items.isEmpty)
        await client.release()
        await refresh.value
        XCTAssertTrue(tracker.snapshot.roots.isEmpty)
        XCTAssertTrue(tracker.snapshot.items.isEmpty)
    }
}
