import AppKit
import SwiftUI

extension View {
    /// Keeps the window that shows this view out of screen capture and screen sharing for as long
    /// as the view is on screen (`NSWindow.sharingType = .none`), then puts the window's previous
    /// setting back. For a view that shows a credential, such as the pairing QR.
    func hiddenFromScreenSharing() -> some View {
        background(ScreenSharingGuard())
    }
}

private struct ScreenSharingGuard: NSViewRepresentable {
    func makeNSView(context: Context) -> GuardView { GuardView() }
    func updateNSView(_ view: GuardView, context: Context) {}
    static func dismantleNSView(_ view: GuardView, coordinator: ()) { view.release() }

    final class GuardView: NSView {
        private weak var guarded: NSWindow?
        private var previous: NSWindow.SharingType = .readOnly

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            release()
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, guarded == nil else { return }
            previous = window.sharingType
            window.sharingType = .none
            guarded = window
        }

        func release() {
            guarded?.sharingType = previous
            guarded = nil
        }
    }
}
