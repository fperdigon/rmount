import XCTest
@testable import RMountCore

func dupSftp(host: String = "nas", port: Int = 22, user: String = "u", path: String = "/share") -> Backend {
    .sftp(SFTPConfig(host: host, port: port, user: user, remotePath: path, authKind: .password))
}

/// Names, connection identity and mount folders that must not be shared by two remotes.
final class RemoteUniquenessTests: XCTestCase {
    private func check(_ r: Remote, _ existing: [Remote], previous: Remote? = nil) throws {
        try RemoteName.validateUnique(r, among: existing, previous: previous)
    }

    func testSameNameIgnoringCaseAndSpacesIsRejected() {
        let a = makeRemote(name: "NAS", backend: dupSftp())
        let b = makeRemote(name: " nas ", backend: dupSftp(host: "other"))
        XCTAssertThrowsError(try check(b, [a])) { XCTAssertEqual($0 as? RemoteNameError, .duplicate(existing: "NAS")) }
        XCTAssertTrue((RemoteNameError.duplicate(existing: "NAS").errorDescription ?? "").contains("NAS"))
    }

    func testSameConnectionWithNormalisedPathIsRejected() {
        let a = makeRemote(name: "A", backend: dupSftp(path: "/SHARE"))
        for path in ["SHARE", "/SHARE/", "//SHARE//"] {
            let b = makeRemote(name: "B", backend: dupSftp(path: path))
            XCTAssertThrowsError(try check(b, [a]), path) {
                XCTAssertEqual($0 as? RemoteNameError, .duplicateConfiguration(existing: "A"))
            }
        }
        XCTAssertTrue((RemoteNameError.duplicateConfiguration(existing: "A").errorDescription ?? "").contains("\"A\""))
    }

    func testDifferentUserHostPortOrPathIsNotADuplicate() throws {
        let a = makeRemote(name: "A", backend: dupSftp())
        for (i, b) in [dupSftp(user: "v"), dupSftp(host: "nas2"), dupSftp(port: 2222), dupSftp(path: "/other")].enumerated() {
            XCTAssertNoThrow(try check(makeRemote(name: "B\(i)", backend: b), [a]))
        }
        // The host compares without case.
        XCTAssertThrowsError(try check(makeRemote(name: "C", backend: dupSftp(host: "NAS")), [a]))
    }

    func testFTPS3AndRcloneIdentity() {
        let ftpA = makeRemote(name: "f1", backend: ftpBackend())
        XCTAssertThrowsError(try check(makeRemote(name: "f2", backend: ftpBackend()), [ftpA]))
        XCTAssertNoThrow(try check(makeRemote(name: "f3", backend: dupSftp()), [ftpA]))
        let s = makeRemote(name: "s1", backend: s3Backend(prefix: "a/b"))
        XCTAssertThrowsError(try check(makeRemote(name: "s2", backend: s3Backend(prefix: "/a/b/")), [s]))
        XCTAssertNoThrow(try check(makeRemote(name: "s3", backend: s3Backend(prefix: "c")), [s]))
        let w = makeRemote(name: "w1", backend: webdavBackend(remotePath: "docs"))
        XCTAssertThrowsError(try check(makeRemote(name: "w2", backend: webdavBackend(remotePath: "/docs/")), [w]))
        XCTAssertNoThrow(try check(makeRemote(name: "w3", backend: webdavBackend(remotePath: "other")), [w]))
    }

    func testNamesThatShareAMountFolderAreRejected() {
        let a = makeRemote(name: "a:b", backend: dupSftp())
        let b = makeRemote(name: "A-B", backend: dupSftp(host: "x"))
        XCTAssertThrowsError(try check(b, [a])) {
            XCTAssertEqual($0 as? RemoteNameError, .duplicateMountpoint(existing: "a:b"))
        }
        XCTAssertTrue((RemoteNameError.duplicateMountpoint(existing: "a:b").errorDescription ?? "").contains("a:b"))
    }

    func testEditingKeepsItsOwnNameAndLegacyDuplicatesStayEditable() throws {
        // Two saved remotes that already clash (an old file): each can still be edited.
        let a = makeRemote(name: "NAS", backend: dupSftp())
        var b = makeRemote(name: "NAS", backend: dupSftp())
        b.autoMount = true
        XCTAssertNoThrow(try check(b, [a, b], previous: b))
        var renamed = b; renamed.name = "NAS2"
        XCTAssertNoThrow(try check(renamed, [a, b], previous: b))
        let other = makeRemote(name: "Other", backend: dupSftp(host: "o"))
        var taken = b; taken.name = "other"
        XCTAssertThrowsError(try check(taken, [a, b, other], previous: b))
    }
}

final class ChildRegistryTests: XCTestCase {
    private let uuid = "12345678-ABCD-4EF0-9876-0123456789AB"
    private var dir: URL!
    override func setUpWithError() throws { dir = try makeTempDir() }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func cmd(_ port: Int) -> String {
        "/x/rclone serve nfs r:/a --config /var/T/rmount-rclone-\(uuid)/rclone.conf --addr 127.0.0.1:\(port) --rc --rc-addr 127.0.0.1:9"
    }
    private var cfgDir: String { "/var/T/rmount-rclone-\(uuid)" }

    func testSaveLoadAndClear() {
        let r = ChildRegistry(fileURL: dir.appendingPathComponent("children.json"))
        XCTAssertEqual(r.load(), [])
        let e = ChildRegistry.Entry(pid: 5, ownerPID: 1, configDir: "/a")
        r.save([e])
        XCTAssertEqual(r.load(), [e])
        r.save([])
        XCTAssertEqual(r.load(), [])
        try? "junk".write(to: r.fileURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(r.load(), [])
    }

    func testReapsOnlyVerifiedChildrenOfDeadOwners() {
        let r = ChildRegistry(fileURL: dir.appendingPathComponent("children.json"))
        r.save([
            .init(pid: 10, ownerPID: 900, configDir: cfgDir),       // dead owner, matches: reaped
            .init(pid: 11, ownerPID: 901, configDir: cfgDir),       // owner alive: kept
            .init(pid: 12, ownerPID: 900, configDir: "/other"),     // pid reused by a different config
            .init(pid: 13, ownerPID: 900, configDir: cfgDir),       // pid now a foreign program
            .init(pid: 14, ownerPID: 7, configDir: cfgDir),         // our own pid as owner
        ])
        var killed: [Int32] = []
        let stopped = r.reapStale(processes: [
            .init(pid: 10, ppid: 1, command: cmd(1)), .init(pid: 11, ppid: 1, command: cmd(2)),
            .init(pid: 12, ppid: 1, command: cmd(3)), .init(pid: 13, ppid: 1, command: "/usr/bin/vim x"),
            .init(pid: 14, ppid: 1, command: cmd(4)),
        ], ownPID: 7, isAlive: { $0 == 901 }, terminate: { killed.append($0) })
        XCTAssertEqual(stopped, [10])
        XCTAssertEqual(killed, [10])
        XCTAssertEqual(r.load(), [])     // the record is cleared after a launch-time sweep
    }

    func testStopAllEscalatesToSIGKILLForAProcessThatIgnoresSIGTERM() throws {
        let polite = Process(); polite.executableURL = URL(fileURLWithPath: "/bin/sleep"); polite.arguments = ["60"]
        let stubborn = Process(); stubborn.executableURL = URL(fileURLWithPath: "/bin/sh")
        stubborn.arguments = ["-c", "trap '' TERM; while :; do sleep 1; done"]
        try polite.run(); try stubborn.run()
        Thread.sleep(forTimeInterval: 0.3)     // let the shell install its trap
        let killed = ChildRegistry.stopAll([polite, stubborn], grace: 0.5)
        let end = Date().addingTimeInterval(5)
        while (polite.isRunning || stubborn.isRunning) && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertFalse(polite.isRunning)
        XCTAssertFalse(stubborn.isRunning)
        XCTAssertEqual(killed, 1)
    }
}
