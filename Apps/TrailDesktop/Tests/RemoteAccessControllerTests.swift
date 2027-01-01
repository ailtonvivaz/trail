import Foundation
import Observation
import Synchronization
import Testing
import TrailClient
import UserNotifications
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
        let service = RemoteAccessSpy(pending: true)
        let controller = RemoteAccessController(service: service)
        await controller.refreshAsApprover()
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

    @Test("Presence is renewed only at an attended Mac and does not poll the pending list")
    func approverNeedsPresence() async {
        let service = RemoteAccessSpy(pending: true)
        let controller = RemoteAccessController(service: service)
        await controller.renewPresence(attended: true)
        #expect(controller.status == nil)
        await controller.renewPresence(attended: false)
        #expect(service.approverReads == 1)
        await controller.renewPresence(attended: true)
        #expect(service.approverReads == 2)
        #expect(controller.pendingRequest?.requestID == "r1")
        #expect(service.actions == [])
    }

    @Test("A nearby notice contains no digits and only the visible approval window can acknowledge the code")
    func nearbyNotice() async throws {
        let service = RemoteAccessSpy(pending: true, nearby: true)
        let notifier = NoticeSpy()
        let controller = RemoteAccessController(service: service, notifier: notifier)
        await controller.refresh()
        #expect(controller.pendingRequest == nil)
        await controller.markShown(requestID: "r1", inApprovalWindow: true)
        await controller.refreshAsApprover()
        let request = try #require(controller.pendingRequest)
        let notice = RemotePairingApprovalNotice(request)
        let content = RemotePairingNotifier.approvalContent(notice)
        #expect(notice.linkCode == nil)
        #expect(content.categoryIdentifier == RemotePairingNotifier.nearbyCategoryID)
        #expect(content.userInfo as? [String: String] == ["requestID": "r1"])
        let containsDigits = content.body.contains { $0.isNumber }
        #expect(!containsDigits)
        #expect(notifier.requested == ["r1"])
        await notifier.shownCallbacks[0]()
        await controller.markShown(requestID: "r1")
        #expect(service.calls == [])
        await controller.markShown(requestID: "r1", inApprovalWindow: true)
        #expect(service.calls == ["shown r1"])
        #expect(controller.pendingRequest?.confirmationCode == "042816")
        #expect(RemotePairingApprovalSheet.spaced(request.confirmationCode) == "042 816")
        #expect(RemotePairingApprovalSheet.spoken(request.confirmationCode) == "0 4 2 8 1 6")
    }

    @Test("A nearby request can be refused before verification and cannot be allowed from a notice")
    func nearbyEarlyDecision() async throws {
        let service = RemoteAccessSpy(pending: true, nearby: true)
        let controller = RemoteAccessController(service: service)
        await controller.refreshAsApprover()
        let request = try #require(controller.pendingRequest)
        #expect(!RemotePairingApprovalSheet.canAllow(request, delayElapsed: true))
        await controller.decide(request, allow: true)
        await controller.decide(requestID: request.requestID, allow: true, code: "042816")
        await controller.decide(request, allow: false)
        #expect(service.actions == [.refuse(requestID: "r1")])
        #expect(service.calls == [])
    }

    @Test("A verified observation replaces the code, waits for the click, and retires the prompt on expiry")
    func nearbyObservation() async throws {
        let service = RemoteAccessSpy(pending: true, nearby: true)
        let notifier = NoticeSpy()
        let controller = RemoteAccessController(service: service, notifier: notifier)
        let observation = Task { await controller.observe(isAttended: { true }) }
        defer { observation.cancel() }
        service.publish()
        for await ready in Observations({ controller.pendingRequest != nil }) where ready { break }
        let entering = try #require(controller.pendingRequest)
        #expect(entering.confirmationCode == "042816")
        #expect(service.approverReads == 1)
        #expect(!controller.selectPrompt(requestID: "gone"))
        #expect(controller.selectPrompt(requestID: "r1"))
        service.publishVerified()
        for await ready in Observations({ controller.pendingRequest?.codeVerified == true }) where ready { break }
        let verified = try #require(controller.pendingRequest)
        #expect(verified.confirmationCode == "")
        #expect(!RemotePairingApprovalSheet.canAllow(verified, delayElapsed: false))
        #expect(RemotePairingApprovalSheet.canAllow(verified, delayElapsed: true))
        await controller.decide(entering, allow: true)
        await controller.decide(requestID: "r1", allow: true, code: nil)
        #expect(service.actions == [])
        #expect(service.calls == [])
        service.setPending(false)
        service.publish()
        for await gone in Observations({ controller.pendingRequest == nil }) where gone { break }
        await controller.decide(verified, allow: true)
        #expect(service.actions == [])
        #expect(notifier.requested == ["r1"])
        #expect(notifier.withdrawn == ["r1"])
    }

    @Test("Only an explicit post-verification decision allows a nearby request")
    func nearbyAllow() async throws {
        let service = RemoteAccessSpy(pending: true, nearby: true)
        let controller = RemoteAccessController(service: service)
        service.publishVerified()
        await controller.refreshAsApprover()
        let verified = try #require(controller.pendingRequest)
        await controller.decide(verified, allow: true)
        #expect(service.actions == [.allow(requestID: "r1")])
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
    func requestApproval(_ request: RemotePairingApprovalNotice, shown: @escaping @MainActor () async -> Void) {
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
        var verified = false
        var shown = false
    }
    private let state = Mutex(State())
    private let directPairing: Bool
    private let nearby: Bool
    private let observations = AsyncThrowingStream<DesktopObserved<TrailRemoteAccessStatus>, any Error>.makeStream()

    init(pending: Bool = false, directPairing: Bool = false, nearby: Bool = false) {
        state.withLock { $0.pending = pending }
        self.directPairing = directPairing
        self.nearby = nearby
    }

    var actions: [TrailRemoteAccessAction] { state.withLock { $0.actions } }
    var calls: [String] { state.withLock { $0.calls } }
    var approverReads: Int { state.withLock { $0.approverReads } }
    func fail() { state.withLock { $0.failing = true } }
    func setPending(_ pending: Bool) { state.withLock { $0.pending = pending } }

    func observeRemoteAccess() async -> AsyncThrowingStream<DesktopObserved<TrailRemoteAccessStatus>, any Error> {
        observations.stream
    }

    func publish() {
        observations.continuation.yield(.value(status()))
    }

    func publishVerified() {
        state.withLock {
            $0.verified = true
            $0.shown = true
        }
        publish()
    }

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
        return status(approver: true)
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
        state.withLock {
            $0.calls.append("shown \(requestID)")
            $0.shown = true
        }
        return status()
    }

    func resumeNearbyPairing() async throws -> TrailRemoteAccessStatus {
        state.withLock { $0.calls.append("resume") }
        return status()
    }

    private func status(approver: Bool = false) -> TrailRemoteAccessStatus {
        let (pending, verified, shown) = state.withLock { ($0.pending, $0.verified, $0.shown) }
        let code = nearby ? (approver && !verified ? "042816" : "") : "123456"
        return TrailRemoteAccessStatus(
            enabled: true,
            listening: true,
            port: 7411,
            addresses: ["192.0.2.20"],
            daemonID: "d1",
            fingerprint: "ab",
            pairingSession: nil,
            pendingRequests: pending
                ? [TrailRemotePairingRequest(
                    requestID: "r1", deviceName: "iPhone", deviceModel: "iPhone18,1",
                    confirmationCode: code, requestedAt: Date(timeIntervalSince1970: 1),
                    kind: nearby ? .nearby : .link, shown: shown, codeVerified: verified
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
