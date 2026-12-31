import AppKit
import SwiftUI
import TrailClient

/// The approval window follows the request opened from Settings or a notice and closes when
/// there is nothing left to review. Closing the window itself never decides the request.
@MainActor
final class RemotePairingApprovalWindowController: NSWindowController, NSWindowDelegate {
    private let controller: RemoteAccessController
    private let presence: AppPresenceController
    private var renderedRequestID: String?

    init(controller: RemoteAccessController, presence: AppPresenceController) {
        self.controller = controller
        self.presence = presence
        let window = NSWindow(contentViewController: NSViewController())
        window.styleMask = [.titled, .closable]
        window.title = String(localized: "remote.approval_window")
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        super.init(window: window)
        window.delegate = self
        window.contentViewController = NSHostingController(
            rootView: RemotePairingApprovalPanel(controller: controller) { [weak self] id in
                guard let self, self.controller.pendingRequest?.requestID == id else { return }
                self.renderedRequestID = id
                guard let id else {
                    self.window?.close()
                    return
                }
                self.window?.makeFirstResponder(nil)
                self.acknowledgeVisiblePrompt(id)
            }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// A notice may be old. Open only the request the person chose.
    func present(requestID: String, presentation: RemotePairingApprovalPresentation = .bringForward) async {
        guard MacSessionPresence.isAtTheMac() else { return }
        if !controller.selectPrompt(requestID: requestID) {
            await controller.refreshAsApprover()
            guard controller.selectPrompt(requestID: requestID) else { return }
        }
        guard let window else { return }
        window.center()
        switch presentation {
        case .bringForward:
            presence.bringForward(window)
        case .floatAbove:
            presence.showWithoutActivating(window)
            NSApp.requestUserAttention(.informationalRequest)
        }
        acknowledgeVisiblePrompt(requestID)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if let request = controller.pendingRequest { acknowledgeVisiblePrompt(request.requestID) }
    }

    private func acknowledgeVisiblePrompt(_ id: String) {
        Task { [weak self] in
            guard let self, let window = self.window, window.isVisible, window.occlusionState.contains(.visible),
                  MacSessionPresence.isAtTheMac(), renderedRequestID == id,
                  controller.pendingRequest?.requestID == id else { return }
            window.displayIfNeeded()
            await controller.markShown(requestID: id, inApprovalWindow: true)
        }
    }
}

private struct RemotePairingApprovalPanel: View {
    let controller: RemoteAccessController
    let promptChanged: (String?) -> Void

    var body: some View {
        Group {
            if let request = controller.pendingRequest {
                RemotePairingApprovalSheet(request: request) { allow in
                    Task { await controller.decide(request, allow: allow) }
                }
                .id(request.requestID)
            } else {
                Color.clear.frame(width: 316, height: 1)
            }
        }
        .hiddenFromScreenSharing()
        .onChange(of: controller.pendingRequest?.requestID, initial: true) { _, id in promptChanged(id) }
    }
}
