import XCTest
@testable import RMountCore

final class MountpointReservationTests: XCTestCase {
    private var base: URL!
    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("rmount-resv-\(UUID().uuidString)")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    func testConcurrentReservationsWithTheSameNameGetDistinctPaths() throws {
        let m = Mounter(mountBase: base)
        let lock = NSLock()
        var paths: [String] = []
        DispatchQueue.concurrentPerform(iterations: 24) { _ in
            if let p = try? m.reserveMountpoint(name: "NAS", owner: UUID()) {
                lock.withLock { paths.append(p) }
            }
        }
        XCTAssertEqual(paths.count, 24)
        XCTAssertEqual(Set(paths).count, 24)
        XCTAssertTrue(paths.contains(base.appendingPathComponent("NAS").path))
        XCTAssertTrue(paths.contains(base.appendingPathComponent("NAS-2").path))
    }

    func testReleaseFreesTheFolderAndOwnerKeepsItsOwn() throws {
        let m = Mounter(mountBase: base)
        let a = UUID(), b = UUID()
        let first = try m.reserveMountpoint(name: "NAS", owner: a)
        XCTAssertEqual(try m.reserveMountpoint(name: "NAS", owner: a), first)
        XCTAssertEqual(try m.reserveMountpoint(name: "NAS", owner: b), base.appendingPathComponent("NAS-2").path)
        m.releaseMountpoint(owner: a)
        XCTAssertEqual(try m.reserveMountpoint(name: "NAS", owner: UUID()), first)
    }

    func testReservationSkipsFoldersWithContent() throws {
        let m = Mounter(mountBase: base)
        let first = try m.reserveMountpoint(name: "NAS", owner: UUID())
        try "x".write(toFile: first + "/f", atomically: true, encoding: .utf8)
        XCTAssertEqual(try m.reserveMountpoint(name: "NAS", owner: UUID()), base.appendingPathComponent("NAS-2").path)
    }

    func testOwnLayerDecisions() {
        func l(_ p: Int?) -> Mounter.LocalMount { .init(path: "/x", kind: .nfs, port: p) }
        XCTAssertEqual(Mounter.ownLayer(in: [], port: 1), .unknown)
        XCTAssertEqual(Mounter.ownLayer(in: [l(1)], port: 1), .top)
        XCTAssertEqual(Mounter.ownLayer(in: [l(2)], port: 1), .absent)
        XCTAssertEqual(Mounter.ownLayer(in: [l(1), l(2), l(3)], port: 3), .top)
        XCTAssertEqual(Mounter.ownLayer(in: [l(1), l(2), l(3)], port: 2), .shadowed)
        XCTAssertEqual(Mounter.ownLayer(in: [l(1), l(2), l(3)], port: 9), .absent)
        XCTAssertEqual(Mounter.ownLayer(in: [l(1), l(nil)], port: 1), .unknown)
        XCTAssertFalse((Mounter.MountError.shadowed(mountpoint: "/x").errorDescription ?? "").isEmpty)
    }

    func testStackedNFSMountsKeepTheirOwnPorts() {
        let mount = """
        127.0.0.1:/ on /Users/u/rmount/NAS (nfs, nodev, nosuid, mounted by u)
        127.0.0.1:/ on /Users/u/rmount/NAS (nfs, nodev, nosuid, mounted by u)
        """
        let nfsstat = """
        /Users/u/rmount/NAS from 127.0.0.1:/
          Flags: vers=3,tcp,port=5001,mountport=5001
        /Users/u/rmount/NAS from 127.0.0.1:/
          Flags: vers=3,tcp,port=5002,mountport=5002
        """
        let mounts = Mounter.parseLocalMounts(mountOutput: mount, nfsstatOutput: nfsstat, mountBase: "/Users/u/rmount")
        XCTAssertEqual(mounts.map(\.port), [5001, 5002])
    }
}

final class LeakedRcloneTests: XCTestCase {
    private let uuid = "12345678-ABCD-4EF0-9876-0123456789AB"
    private func cmd(_ port: Int) -> String {
        "/x/rclone serve nfs r:/a --config /var/T/rmount-rclone-\(uuid)/rclone.conf --addr 127.0.0.1:\(port) --rc --rc-addr 127.0.0.1:9 --user u --pass p"
    }

    func testOnlyOwnUnknownRMountChildrenAreLeaks() {
        let procs: [OrphanReaper.ProcessInfo] = [
            .init(pid: 10, ppid: 100, command: cmd(1)),
            .init(pid: 11, ppid: 100, command: cmd(2)),
            .init(pid: 12, ppid: 555, command: cmd(3)),
            .init(pid: 13, ppid: 100, command: "/opt/homebrew/bin/rclone serve nfs r: --addr 127.0.0.1:4"),
        ]
        XCTAssertEqual(OrphanReaper.leakedChildren(procs, ownPID: 100, knownPIDs: [11]).map(\.pid), [10])
    }
}

final class TimeLimitTests: XCTestCase {
    func testReturnsWorkResultWhenFast() async {
        let v = await TimeLimit.run(seconds: 5, fallback: 0) { 42 }
        XCTAssertEqual(v, 42)
    }

    func testReturnsFallbackWhenWorkHangs() async {
        let start = Date()
        let v = await TimeLimit.run(seconds: 0.2, fallback: -1) {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            return 1
        }
        XCTAssertEqual(v, -1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testQuitDecision() {
        XCTAssertTrue(TimeLimit.shouldQuit(warning: false, userConfirmed: false, aborted: false))
        XCTAssertFalse(TimeLimit.shouldQuit(warning: true, userConfirmed: false, aborted: false))
        XCTAssertTrue(TimeLimit.shouldQuit(warning: true, userConfirmed: true, aborted: false))
        XCTAssertTrue(TimeLimit.shouldQuit(warning: true, userConfirmed: false, aborted: true))
    }
}

@MainActor
final class DuplicateSessionTests: DebugTestCase {
    private let pw = SFTPSecrets(password: "pw", privateKeyPath: nil, keyPassphrase: nil)
    private var keychain: InMemorySecretStore!

    private func fixture() throws -> (manager: SessionManager, mounter: FakeMounter, store: RemoteStore, dir: URL) {
        try FakeRclone.requirePython()
        let dir = try makeTempDir()
        let rclone = try FakeRclone.make(in: dir)
        let store = RemoteStore(directory: dir)
        keychain = InMemorySecretStore()
        let mounter = FakeMounter(mountBase: dir.appendingPathComponent("mnt"))
        mounter.realMountpoints = true
        let manager = SessionManager(
            store: store, keychain: keychain, mounter: mounter,
            logsDir: dir.appendingPathComponent("logs"),
            legacyCacheRoot: dir.appendingPathComponent("no-legacy"), rcloneBinary: rclone.binary,
            finderBadgeTracker: FinderBadgeTracker(writer: NoopFinderBadgeStatusWriter()))
        manager.allowMissingHostKeyVerifier = true
        addDebugTeardownBlock { @MainActor in
            manager.shutdownAll()
            for s in manager.sessions { try? await manager.delete(s.id) }
            try? FileManager.default.removeItem(at: dir)
        }
        return (manager, mounter, store, dir)
    }

    func testAddAndUpdateRejectDuplicates() throws {
        let f = try fixture()
        let a = makeRemote(name: "NAS", backend: dupSftp(), proto: .nfs)
        try f.manager.add(a, sftpSecrets: pw)
        XCTAssertThrowsError(try f.manager.add(makeRemote(name: "nas", backend: dupSftp(host: "y")), sftpSecrets: pw))
        XCTAssertThrowsError(try f.manager.add(makeRemote(name: "Other", backend: dupSftp(path: "share/")), sftpSecrets: pw)) {
            XCTAssertEqual($0 as? RemoteNameError, .duplicateConfiguration(existing: "NAS"))
        }
        let b = makeRemote(name: "B", backend: dupSftp(user: "v"))
        try f.manager.add(b, sftpSecrets: pw)
        var clash = b; clash.name = "NAS"
        XCTAssertThrowsError(try f.manager.update(clash))
        clash = b; clash.backend = dupSftp()
        XCTAssertThrowsError(try f.manager.update(clash))
        XCTAssertEqual(try f.store.load().count, 2)
        XCTAssertNotNil(f.manager.conflictMessage(for: makeRemote(name: "NAS", backend: dupSftp(host: "z"))))
        XCTAssertNil(f.manager.conflictMessage(for: makeRemote(name: "Fresh", backend: dupSftp(host: "z"))))
    }

    func testFileWithDuplicatesLoadsAndBothMountOnDifferentFolders() async throws {
        let f = try fixture()
        let one = makeRemote(name: "NAS", backend: dupSftp(path: "/a"), proto: .nfs)
        let two = makeRemote(name: "NAS", backend: dupSftp(path: "/a"), proto: .nfs)
        try f.store.save([one, two])
        for r in [one, two] { try keychain.set(remoteID: r.id, kind: .password, value: "pw") }
        try f.manager.reload()
        XCTAssertEqual(f.manager.sessions.count, 2)
        var edited = two; edited.autoMount = true
        XCTAssertNoThrow(try f.manager.update(edited))
        async let m1: Void = f.manager.mount(remoteID: one.id)
        async let m2: Void = f.manager.mount(remoteID: two.id)
        try await m1; try await m2
        let mps = f.manager.sessions.compactMap(\.mountpoint)
        XCTAssertEqual(mps.count, 2)
        XCTAssertEqual(Set(mps).count, 2)
    }

    func testUnmountingOneOfTwoSameNameSessionsLeavesTheOther() async throws {
        let f = try fixture()
        let one = makeRemote(name: "NAS", backend: dupSftp(path: "/a"), proto: .nfs)
        let two = makeRemote(name: "NAS", backend: dupSftp(path: "/a"), proto: .nfs)
        try f.store.save([one, two])
        for r in [one, two] { try keychain.set(remoteID: r.id, kind: .password, value: "pw") }
        try f.manager.reload()
        async let m1: Void = f.manager.mount(remoteID: one.id)
        async let m2: Void = f.manager.mount(remoteID: two.id)
        try await m1; try await m2
        let s1 = try XCTUnwrap(f.manager.sessions.first { $0.id == one.id })
        let s2 = try XCTUnwrap(f.manager.sessions.first { $0.id == two.id })
        let mp1 = try XCTUnwrap(s1.mountpoint)
        XCTAssertNotEqual(mp1, s2.mountpoint)
        let port1 = try XCTUnwrap(s1.servePort)
        XCTAssertNotEqual(port1, s2.servePort)

        try await f.manager.unmount(remoteID: one.id)
        XCTAssertEqual(f.mounter.unmounted, [mp1])
        XCTAssertEqual(f.mounter.unmountedPorts, [port1])
        XCTAssertEqual(s1.status, .idle)
        guard case .mounted = s2.status else { return XCTFail("other session was touched: \(s2.status)") }
        try await f.manager.unmount(remoteID: two.id)
    }

    func testDeleteFromStuckStoppingStateUnmountsAndRemoves() async throws {
        let f = try fixture()
        let r = makeRemote(name: "NAS", backend: dupSftp(), proto: .nfs)
        try f.manager.add(r, sftpSecrets: pw)
        try await f.manager.mount(remoteID: r.id)
        let s = try XCTUnwrap(f.manager.sessions.first)
        let mp = try XCTUnwrap(s.mountpoint)
        let proc = try XCTUnwrap(s.rcloneProcess)
        s.transition(to: .stopping)
        try await f.manager.delete(r.id)
        XCTAssertEqual(f.mounter.unmounted, [mp])
        XCTAssertEqual(f.mounter.forced, [true])
        XCTAssertTrue(f.manager.sessions.isEmpty)
        XCTAssertEqual(try f.store.load().count, 0)
        proc.stopAndReap()
        XCTAssertFalse(proc.isRunning)
    }

    func testDeleteSurfacesUnmountErrorAndKeepsTheRemote() async throws {
        let f = try fixture()
        let r = makeRemote(name: "NAS", backend: dupSftp(), proto: .nfs)
        try f.manager.add(r, sftpSecrets: pw)
        try await f.manager.mount(remoteID: r.id)
        f.mounter.failUnmount = true
        do { try await f.manager.delete(r.id); XCTFail("expected an error") } catch {}
        XCTAssertEqual(f.manager.sessions.count, 1)
        XCTAssertEqual(try f.store.load().count, 1)
        f.mounter.failUnmount = false
        try await f.manager.delete(r.id)
        XCTAssertTrue(f.manager.sessions.isEmpty)
    }

    func testForcedUnmountRetriesAStuckStoppingSession() async throws {
        let f = try fixture()
        let r = makeRemote(name: "NAS", backend: dupSftp(), proto: .nfs)
        try f.manager.add(r, sftpSecrets: pw)
        try await f.manager.mount(remoteID: r.id)
        let s = try XCTUnwrap(f.manager.sessions.first)
        s.transition(to: .stopping)
        try await f.manager.unmount(remoteID: r.id)
        XCTAssertTrue(f.mounter.unmounted.isEmpty)
        try await f.manager.unmount(remoteID: r.id, force: true)
        XCTAssertEqual(s.status, .idle)
        XCTAssertEqual(f.mounter.unmounted.count, 1)
    }

    func testReapLeakedRcloneStopsOnlyUnknownOwnChildren() async throws {
        let f = try fixture()
        let r = makeRemote(name: "NAS", backend: dupSftp(), proto: .nfs)
        try f.manager.add(r, sftpSecrets: pw)
        try await f.manager.mount(remoteID: r.id)
        let live = try XCTUnwrap(f.manager.sessions.first?.rcloneProcess).processIdentifier
        let uuid = "12345678-ABCD-4EF0-9876-0123456789AB"
        func cmd(_ port: Int) -> String {
            "/x/rclone serve nfs r:/a --config /var/T/rmount-rclone-\(uuid)/rclone.conf --addr 127.0.0.1:\(port) --rc --rc-addr 127.0.0.1:9"
        }
        let me: Int32 = 4242
        var killed: [Int32] = []
        let stopped = f.manager.reapLeakedRclone(processes: [
            .init(pid: live, ppid: me, command: cmd(1)),
            .init(pid: 90001, ppid: me, command: cmd(2)),
            .init(pid: 90002, ppid: 1, command: cmd(3)),
            .init(pid: 90003, ppid: me, command: "rclone serve nfs x: --addr 127.0.0.1:5"),
        ], ownPID: me, terminate: { killed.append($0) })
        XCTAssertEqual(stopped, [90001])
        XCTAssertEqual(killed, [90001])
        try await f.manager.unmount(remoteID: r.id)
    }
}
