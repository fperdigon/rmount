import SwiftUI
import AppKit
import RMountCore

@main
struct RMountApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var menuBar: MenuBarController?
    var loginItemManager: LoginItemManager?
    private let quitGate = QuitGate()
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `kill`/`pkill`, logout and shell Ctrl-C send SIGTERM/SIGINT. Without a handler the
        // process dies without running applicationWillTerminate, leaving dead mounts behind
        // ("Server connections interrupted"). Route them through the normal quit path.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApp.terminate(nil) }
            src.resume()
            signalSources.append(src)
        }
        do {
            let bundleID = Bundle.main.bundleIdentifier ?? "ai.rmount"
            // Aliases of the names used while the app was called macsh: data under the old
            // bundle id is carried over on first launch, and the old names stay readable.
            let legacyIDs = LegacyNames.legacyBundleIDs(for: bundleID)
            let supportDir = try AppPaths.applicationSupport(bundleID: bundleID, legacyBundleIDs: legacyIDs)
            let store = RemoteStore(directory: supportDir)
            let keychain = KeychainService(serviceName: bundleID, legacyServiceNames: legacyIDs)
            let mounter = Mounter()
            let prefs = UserPreferences(legacyDomains: legacyIDs)
            let binary = try RcloneBinary.resolve(prefs: prefs)
            let knownHosts = supportDir.appendingPathComponent("known_hosts").path
            let prompter = HostKeyAlertPrompter()
            let verifier = HostKeyVerifier(knownHostsPath: knownHosts, prompter: prompter)
            let manager = SessionManager(
                store: store,
                keychain: keychain,
                mounter: mounter,
                logsDir: supportDir.appendingPathComponent("logs", isDirectory: true),
                rcloneBinary: binary,
                hostKeyVerifier: verifier,
                transfersBanditDirectory: supportDir.appendingPathComponent("transfers-bandit", isDirectory: true)
            )
            try manager.reload()
            manager.sweepStaleTempItems()
            loginItemManager = LoginItemManager()
            menuBar = MenuBarController(manager: manager, loginItemManager: loginItemManager!, prefs: prefs)
            manager.autoMountAll()
            if let notice = manager.storeNotice {
                let alert = NSAlert()
                alert.messageText = "Some remotes could not be read"
                alert.informativeText = notice
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "RMount failed to start"
            alert.informativeText = String(describing: error)
            alert.alertStyle = .critical
            alert.addButton(withTitle: "Quit")
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let menuBar else { return .terminateNow }
        switch quitGate.request() {
        case .terminateNow: return .terminateNow
        case .ignore: return .terminateCancel
        case .startConfirmation:
            // Not `.terminateLater`: AppKit would wait in a nested loop that blocks the main queue
            // and the confirmation could never run. Cancel now, ask, then terminate again.
            Task { @MainActor in
                let shouldQuit = await menuBar.confirmQuit()
                if quitGate.finish(approved: shouldQuit) { NSApp.terminate(nil) }
            }
            return .terminateCancel
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Last resort, independent of the main thread: if cleanup hangs, stop the tracked rclone
        // processes and exit anyway (the next start reconciles leftovers).
        if let url = menuBar?.manager.childRegistryURL {
            DispatchQueue.global().asyncAfter(deadline: .now() + 12) {
                ChildRegistry(fileURL: url).killAll(grace: 1)
                _exit(0)
            }
        }
        menuBar?.manager.shutdownAll()
    }
}
