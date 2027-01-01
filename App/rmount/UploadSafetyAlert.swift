import AppKit
import RMountCore

@MainActor
enum UploadSafetyAlert {
    static func confirm(_ warning: UploadWarning?) -> Bool {
        guard let warning else { return true }
        let alert = NSAlert()
        alert.messageText = warning.messageText
        alert.informativeText = warning.informativeText
        alert.alertStyle = .warning
        alert.addButton(withTitle: warning.waitButtonTitle)
        alert.addButton(withTitle: warning.confirmButtonTitle)
        let response = alert.runModal()
        // `.abort` means Quit was chosen in the menu while this dialog was open: quit anyway.
        return TimeLimit.shouldQuit(warning: true, userConfirmed: response == .alertSecondButtonReturn,
                                    aborted: response == .abort)
    }
}
