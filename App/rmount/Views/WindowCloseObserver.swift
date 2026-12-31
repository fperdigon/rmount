import AppKit
import SwiftUI

/// Calls `onClose` when the window holding this view closes. SwiftUI's `onDisappear` does not
/// fire for that in a window made by AppKit (`NSHostingController`), as the Add/Edit windows are.
struct WindowCloseObserver: NSViewRepresentable {
    let onClose: () -> Void

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.onClose = onClose
        return view
    }

    func updateNSView(_ view: Probe, context: Context) { view.onClose = onClose }

    final class Probe: NSView {
        var onClose: () -> Void = {}
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObserving()
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in self?.onClose() }
        }

        private func stopObserving() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
        }

        deinit { stopObserving() }
    }
}
