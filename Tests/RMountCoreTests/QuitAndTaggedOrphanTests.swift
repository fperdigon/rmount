import XCTest
@testable import RMountCore

final class TaggedOrphanTests: XCTestCase {
    /// The config folder exactly as `RcloneProcess` names it, and the legacy tagless form.
    private var tagged: String { "/var/folders/x/T/" + TempNaming.rclonePrefix + TempNaming.tag + "-" + UUID().uuidString }
    private var legacy: String { "/var/folders/x/T/" + TempNaming.rclonePrefix + UUID().uuidString }

    private func cmd(_ dir: String, port: Int = 4000) -> String {
        "/Applications/rmount.app/Contents/Resources/rclone serve nfs r:/a --config \(dir)/rclone.conf --addr 127.0.0.1:\(port) --rc --rc-addr 127.0.0.1:9 --user u --pass p"
    }

    func testRecognisesRealTaggedAndLegacyConfigFolders() throws {
        for dir in [tagged, legacy, "/var/T/rmount-rclone-ai.rmount-lite-\(UUID().uuidString)"] {
            let o = try XCTUnwrap(OrphanReaper.ownedRclone(.init(pid: 5, ppid: 1, command: cmd(dir))), dir)
            XCTAssertEqual(o.configURL.deletingLastPathComponent().path, dir)
            XCTAssertEqual(o.port, 4000)
        }
    }

    func testStillRejectsForeignShapes() {
        for c in [
            "/opt/homebrew/bin/rclone serve nfs r: --config /Users/me/.config/rclone/rclone.conf --addr 127.0.0.1:1 --rc --rc-addr 127.0.0.1:2",
            "rclone serve nfs r: --config /tmp/rmount-rclone-ai.rmount-notauuid/rclone.conf --addr 127.0.0.1:1 --rc --rc-addr 127.0.0.1:2",
            "rclone mount r: /m --config \(tagged)/rclone.conf --addr 127.0.0.1:1 --rc --rc-addr 127.0.0.1:2",
        ] {
            XCTAssertNil(OrphanReaper.ownedRclone(.init(pid: 9, ppid: 1, command: c)), c)
        }
    }

    func testReaperAndLeakAndRegistryAcceptTheRealForm() throws {
        let dir = tagged
        let p = OrphanReaper.ProcessInfo(pid: 77, ppid: 1, command: cmd(dir))
        var killed: [Int32] = []
        let reaper = OrphanReaper(listProcesses: { [p] }, listMounts: { [] }, unmount: { _ in },
                                  terminate: { killed.append($0) }, removeDirectory: { _ in })
        XCTAssertEqual(reaper.reap().killedPIDs, [77])
        XCTAssertEqual(OrphanReaper.leakedChildren([.init(pid: 78, ppid: 50, command: cmd(dir))], ownPID: 50, knownPIDs: []).map(\.pid), [78])

        let tmp = try makeTempDir(); defer { try? FileManager.default.removeItem(at: tmp) }
        let reg = ChildRegistry(fileURL: tmp.appendingPathComponent("c.json"))
        reg.save([.init(pid: 77, ownerPID: 900, configDir: dir)])
        XCTAssertEqual(reg.reapStale(processes: [p], ownPID: 1, isAlive: { _ in false }, terminate: { _ in }), [77])
    }

    func testKillAllStopsOwnedRecordedProcessesOnly() throws {
        let mine = Process(); mine.executableURL = URL(fileURLWithPath: "/bin/sleep"); mine.arguments = ["60"]
        let other = Process(); other.executableURL = URL(fileURLWithPath: "/bin/sleep"); other.arguments = ["60"]
        try mine.run(); try other.run()
        defer { other.terminate() }
        let tmp = try makeTempDir(); defer { try? FileManager.default.removeItem(at: tmp) }
        let reg = ChildRegistry(fileURL: tmp.appendingPathComponent("c.json"))
        reg.save([.init(pid: mine.processIdentifier, ownerPID: getpid(), configDir: "/a"),
                  .init(pid: other.processIdentifier, ownerPID: getpid() + 1, configDir: "/b")])
        reg.killAll(grace: 0.5)
        let end = Date().addingTimeInterval(5)
        while mine.isRunning && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertFalse(mine.isRunning)
        XCTAssertTrue(other.isRunning)
    }
}

final class QuitGateTests: XCTestCase {
    func testFirstRequestStartsConfirmationAndNeverWaits() {
        let g = QuitGate()
        XCTAssertEqual(g.request(), .startConfirmation)
        XCTAssertEqual(g.request(), .ignore)          // a second click while asking
    }

    func testApprovalLetsTheRetryTerminate() {
        let g = QuitGate()
        _ = g.request()
        XCTAssertTrue(g.finish(approved: true))
        XCTAssertEqual(g.request(), .terminateNow)
    }

    func testDeclineAllowsAnotherAttempt() {
        let g = QuitGate()
        _ = g.request()
        XCTAssertFalse(g.finish(approved: false))
        XCTAssertEqual(g.request(), .startConfirmation)
    }
}

final class MenuTitleTests: XCTestCase {
    func testOnlyDuplicateNamesGetAPlace() {
        let a = makeRemote(name: "NAS", backend: dupSftp(path: "/SHARE"))
        let b = makeRemote(name: "nas", backend: dupSftp(path: "/other"))
        let c = makeRemote(name: "Solo", backend: dupSftp(host: "z"))
        let all = [a, b, c]
        XCTAssertEqual(RemoteName.menuTitle(a, among: all), "NAS (/SHARE)")
        XCTAssertEqual(RemoteName.menuTitle(b, among: all), "nas (/other)")
        XCTAssertEqual(RemoteName.menuTitle(c, among: all), "Solo")
        let d = makeRemote(name: "NAS", backend: s3Backend(prefix: ""))
        XCTAssertEqual(RemoteName.menuTitle(d, among: [a, d]), "NAS (bkt)")
        XCTAssertTrue(RemoteName.menuTitle(makeRemote(name: "NAS", backend: dupSftp(path: "")), among: [a]).hasPrefix("NAS ("))
        XCTAssertEqual(RemoteName.menuTitle(makeRemote(name: "NAS", backend: ftpBackend()), among: [a]).hasPrefix("NAS (/pub"), true)
        XCTAssertEqual(RemoteName.menuTitle(makeRemote(name: "NAS", backend: webdavBackend(remotePath: "docs")), among: [a]), "NAS (docs)")
    }
}
