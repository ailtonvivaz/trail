import AppKit
import SwiftUI
import TrailClient

/// The window a pairing request is allowed in, from anywhere: the notice's body opens it, and so does
/// Settings. It floats above the other windows (it is a decision about access to this Mac), shows
/// the first waiting request, and closes itself once none waits (decided here, in the notice, or by
/// the CLI, or expired).
@MainActor
final class RemotePairingApprovalWindowController: NSWindowController {
    private let controller: RemoteAccessController
    private let presence: AppPresenceController

    init(controller: RemoteAccessController, presence: AppPresenceController) {
        self.controller = controller
        self.presence = presence
        let window = NSWindow(contentViewController: NSViewController())
        window.styleMask = [.titled, .closable]
        window.title = String(localized: "remote.approval_window")
        window.level = .floating
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.contentViewController = NSHostingController(
            rootView: RemotePairingApprovalPanel(controller: controller) { [weak window] in window?.close() }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Brings the window forward when a request waits; with none (a stale notice) nothing opens.
    func present() async {
        await controller.refreshAsApprover()
        guard let request = controller.pendingRequest, let window else { return }
        window.center()
        presence.bringForward(window)
        // The prompt is on screen: the device may show its code now.
        await controller.markShown(requestID: request.requestID)
    }
}

private struct RemotePairingApprovalPanel: View {
    let controller: RemoteAccessController
    let finished: () -> Void

    var body: some View {
        Group {
            if let request = controller.pendingRequest {
                RemotePairingApprovalSheet(request: request) { allow in
                    Task { await controller.decide(request, allow: allow) }
                }
            } else {
                Color.clear.frame(width: 316, height: 1)
            }
        }
        .onChange(of: controller.pendingRequest?.requestID) { _, id in
            if id == nil { finished() }
        }
    }
}
