import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailDesktop

@MainActor
struct RemoteAccessControllerTests {
    @Test("Each Settings control runs the same action as the CLI")
    func actions() async {
        let service = RemoteAccessSpy()
        let controller = RemoteAccessController(service: service)
        let request = TrailRemotePairingRequest(
            requestID: "r1", deviceName: "iPhone", deviceModel: "iPhone18,1", confirmationCode: "123456", requestedAt: Date()
        )
        let client = TrailRemoteClient(clientID: "c1", deviceName: "iPad", deviceModel: "iPad16,3", pairedAt: Date(), lastSeenAt: nil)

        await controller.refresh()
        await controller.setEnabled(true)
        await controller.startQRPairing()
        await controller.decide(request, allow: true)
        await controller.decide(request, allow: false)
        await controller.revoke(client)
        await controller.setEnabled(false)

        #expect(service.actions == [
            .status, .enable, .status, .allow(requestID: "r1"), .refuse(requestID: "r1"), .revoke(clientID: "c1"), .disable,
        ])
        // Only the Desktop asks for a QR secret; it keeps the URL in memory, not in the status.
        #expect(service.calls == ["qr"])
        #expect(controller.qrSession?.pairingURL == "trail://pair?x")
        #expect(controller.status?.enabled == true)
    }

    @Test("The first waiting device is what the approval sheet shows")
    func pendingRequest() async {
        let controller = RemoteAccessController(service: RemoteAccessSpy(pending: true))
        await controller.refresh()
        #expect(controller.pendingRequest?.requestID == "r1")
    }

    @Test("A failed change is presented; a failed read keeps the last state")
    func failures() async {
        let service = RemoteAccessSpy()
        let controller = RemoteAccessController(service: service)
        await controller.refresh()
        service.fail()
        await controller.refresh()
        #expect(controller.status != nil)
        #expect(controller.presentedError == nil)
        await controller.setEnabled(true)
        #expect(controller.presentedError != nil)
    }

    @Test("A waiting request is announced once and withdrawn when it ends; a direct pairing is announced once")
    func announcements() async {
        let service = RemoteAccessSpy(pending: true, directPairing: true)
        let notifier = NoticeSpy()
        let controller = RemoteAccessController(service: service, notifier: notifier)
        await controller.refreshAsApprover()
        await controller.refreshAsApprover()
        #expect(notifier.requested == ["r1"])
        #expect(notifier.paired == ["c9"])
        service.setPending(false)
        await controller.refreshAsApprover()
        #expect(notifier.withdrawn == ["r1"])
        #expect(notifier.paired == ["c9"])
    }

    @Test("The daemon is told a request was shown once its notice is posted, and only once")
    func shownAfterNotice() async {
        let service = RemoteAccessSpy(pending: true)
        let notifier = NoticeSpy()
        let controller = RemoteAccessController(service: service, notifier: notifier)
        await controller.refreshAsApprover()
        #expect(!service.calls.contains("shown r1"))
        await notifier.shownCallbacks[0]()
        await controller.markShown(requestID: "r1")
        #expect(service.calls.filter { $0 == "shown r1" }.count == 1)
    }

    @Test("The approval window always shows; the notice only when Trail is not in front")
    func approvalSurfaces() {
        let active = RemotePairingApprovalPresentation(trailIsActive: true)
        #expect(active == .bringForward)
        #expect(!active.postsNotice)
        let inBackground = RemotePairingApprovalPresentation(trailIsActive: false)
        #expect(inBackground == .floatAbove)
        #expect(inBackground.postsNotice)
    }

    @Test("Link, decision with a code and resume go through the service")
    func newCalls() async {
        let service = RemoteAccessSpy()
        let controller = RemoteAccessController(service: service)
        let link = await controller.startLinkPairing()
        await controller.decide(requestID: "r1", allow: true, code: "123456")
        await controller.resumeNearbyPairing()
        #expect(link?.kind == .link)
        #expect(service.calls == ["link", "decide r1 true 123456", "resume"])
    }

    @Test("The QR is forgotten when Settings closes or a device paired from it")
    func qrLifetime() async {
        let controller = RemoteAccessController(service: RemoteAccessSpy())
        await controller.startQRPairing()
        #expect(controller.qrSession != nil)
        controller.closeQRPairing()
        #expect(controller.qrSession == nil)

        // The status reports a device paired by QR: the window is spent.
        let spent = RemoteAccessController(service: RemoteAccessSpy(directPairing: true))
        await spent.startQRPairing()
        #expect(spent.qrSession == nil)
    }

    @Test("Approver presence needs an attended Mac; otherwise the read is a plain status read")
    func approverNeedsPresence() async {
        let service = RemoteAccessSpy()
        let controller = RemoteAccessController(service: service)
        let task = Task { @MainActor in
            await controller.approve(every: .milliseconds(5), isActive: { true }, isAttended: { false })
        }
        try? await Task.sleep(for: .milliseconds(60))
        task.cancel()
        #expect(service.approverReads == 0)
        #expect(service.actions.contains(.status))

        let attended = Task { @MainActor in
            await controller.approve(every: .milliseconds(5), isActive: { true }, isAttended: { true })
        }
        try? await Task.sleep(for: .milliseconds(60))
        attended.cancel()
        #expect(service.approverReads > 0)
    }

    @Test("A session is attended only on the console with the screen unlocked")
    func sessionPresence() {
        #expect(MacSessionPresence.isAttended([MacSessionPresence.onConsoleKey: true]))
        #expect(MacSessionPresence.isAttended([MacSessionPresence.onConsoleKey: true, "CGSSessionScreenIsLocked": false]))
        #expect(!MacSessionPresence.isAttended([MacSessionPresence.onConsoleKey: true, "CGSSessionScreenIsLocked": true]))
        #expect(!MacSessionPresence.isAttended([MacSessionPresence.onConsoleKey: false]))
        #expect(!MacSessionPresence.isAttended([:]))
    }

    @Test("The fingerprint reads in groups of four")
    func grouped() {
        #expect(RemoteAccessSettingsView.grouped("abcd1234ef") == "abcd 1234 ef")
        #expect(
            RemoteAccessSettingsView.shortFingerprint("7fc626b122de189ca81dbdbadf29f0f9")
                == "7fc6 26b1 22de 189c"
        )
        #expect(RemotePairingApprovalSheet.spaced("123456") == "123 456")
    }
}

@MainActor
private final class NoticeSpy: RemotePairingNotifying {
    var requested: [String] = []
    var shownCallbacks: [@MainActor () async -> Void] = []
    var withdrawn: [String] = []
    var paired: [String] = []
    func notifyPaired(deviceName: String, clientID: String) { paired.append(clientID) }
    func requestApproval(_ request: TrailRemotePairingRequest, shown: @escaping @MainActor () async -> Void) {
        requested.append(request.requestID)
        shownCallbacks.append(shown)
    }
    func withdrawApproval(requestID: String) { withdrawn.append(requestID) }
}

private final class RemoteAccessSpy: DesktopRemoteAccessServicing {
    private struct State {
        var actions: [TrailRemoteAccessAction] = []
        var calls: [String] = []
        var failing = false
        var approverReads = 0
        var pending = false
    }
    private let state = Mutex(State())
    private let directPairing: Bool

    init(pending: Bool = false, directPairing: Bool = false) {
        state.withLock { $0.pending = pending }
        self.directPairing = directPairing
    }

    var actions: [TrailRemoteAccessAction] { state.withLock { $0.actions } }
    var calls: [String] { state.withLock { $0.calls } }
    var approverReads: Int { state.withLock { $0.approverReads } }
    func fail() { state.withLock { $0.failing = true } }
    func setPending(_ pending: Bool) { state.withLock { $0.pending = pending } }

    func remoteAccess(_ action: TrailRemoteAccessAction) async throws -> TrailRemoteAccessStatus {
        let failing = state.withLock { state in
            state.actions.append(action)
            return state.failing
        }
        if failing { throw TrailClientError(code: .internal, message: "down") }
        return status()
    }

    func remoteAccessAsApprover() async throws -> TrailRemoteAccessStatus {
        state.withLock { $0.approverReads += 1 }
        return status()
    }

    func startRemotePairing(kind: TrailRemotePairingSecretKind) async throws -> TrailRemotePairingSession {
        state.withLock { $0.calls.append(kind == .link ? "link" : "qr") }
        return TrailRemotePairingSession(
            sessionID: "s1", expiresAt: Date().addingTimeInterval(120), pairingURL: "trail://pair?x", kind: kind
        )
    }

    func decideRemotePairing(requestID: String, allow: Bool, code: String?) async throws -> TrailRemoteAccessStatus {
        state.withLock { $0.calls.append("decide \(requestID) \(allow) \(code ?? "-")") }
        return status()
    }

    func markRemotePairingShown(requestID: String) async throws -> TrailRemoteAccessStatus {
        state.withLock { $0.calls.append("shown \(requestID)") }
        return status()
    }

    func resumeNearbyPairing() async throws -> TrailRemoteAccessStatus {
        state.withLock { $0.calls.append("resume") }
        return status()
    }

    private func status() -> TrailRemoteAccessStatus {
        let pending = state.withLock { $0.pending }
        return TrailRemoteAccessStatus(
            enabled: true,
            listening: true,
            port: 7321,
            addresses: ["192.168.1.20"],
            daemonID: "d1",
            fingerprint: "ab",
            pairingSession: nil,
            pendingRequests: pending
                ? [TrailRemotePairingRequest(
                    requestID: "r1", deviceName: "iPhone", deviceModel: "iPhone18,1",
                    confirmationCode: "123456", requestedAt: Date()
                )]
                : [],
            clients: [],
            recentDirectPairings: directPairing
                ? [TrailRemoteDirectPairing(
                    requestID: "p1", clientID: "c9", deviceName: "iPad", deviceModel: "iPad16,3",
                    origin: nil, pairedAt: Date()
                )]
                : []
        )
    }
}
