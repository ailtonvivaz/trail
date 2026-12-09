import AppKit
import Foundation
import Observation
import TrailLogging
import TrailClient

/// Trail Remote's access to this Mac, app-wide: turning it on and off, pairing an iPhone or iPad,
/// allowing the device that asks, and forgetting paired ones.
///
/// It is also the pairing approver. The daemon takes a nearby request only while an
/// approver read the status in the last ten seconds, and has no push channel for remote access, so
/// `approve` reads it every few seconds for as long as the app runs, whether or not Settings is
/// open. Each new waiting request is posted as a notice (Allow / Refuse), withdrawn once it is
/// decided anywhere; each device that paired straight from the QR gets its "paired" notice once.
/// While Settings shows the state it also reads every second (`watch`).
@MainActor
@Observable
final class RemoteAccessController {
    private(set) var status: TrailRemoteAccessStatus?
    private(set) var isChanging = false
    /// Where the switch is going while the daemon turns remote access on or off: the switch shows
    /// it at once, and turning on shows its progress.
    private(set) var pendingEnabled: Bool?
    /// The open QR window, held here only: the daemon's status never carries its URL (a QR pairs a
    /// device with no approval, so its secret must not be readable by whoever reads the status).
    private(set) var qrSession: TrailRemotePairingSession?
    var presentedError: PresentationError?

    private let service: any DesktopRemoteAccessServicing
    private let notifier: (any RemotePairingNotifying)?
    private static let log = TrailLogger(.desktop, "remote-access")
    /// Waiting requests whose notice was posted, so a request is announced once and withdrawn when it ends.
    @ObservationIgnored private var announcedRequestIDs: Set<String> = []
    /// Waiting requests the person was shown (notice posted, approval window or Settings row up), so
    /// the daemon is told once and the device may then show its code.
    @ObservationIgnored private var shownRequestIDs: Set<String> = []
    /// Direct pairings whose "paired" notice was posted.
    @ObservationIgnored private var announcedPairingIDs: Set<String> = []

    init(service: any DesktopRemoteAccessServicing, notifier: (any RemotePairingNotifying)? = nil) {
        self.service = service
        self.notifier = notifier
    }

    /// Shorter than the daemon's ten-second approver presence, so one lost read does not drop it.
    static let approverInterval: Duration = .seconds(5)

    /// Keeps the Desktop present as the approver and announces what it reads, until cancelled.
    /// `isActive` says whether the daemon is up: a read would otherwise start one (Quit Trail).
    /// `isAttended` says whether a person can be at the Mac (unlocked, on the console): without it
    /// the read is a plain status read, so the daemon does not count an approver and refuses nearby
    /// requests that nobody could answer.
    func approve(
        every interval: Duration = RemoteAccessController.approverInterval,
        isActive: @MainActor () -> Bool,
        isAttended: @MainActor () -> Bool = { MacSessionPresence.isAtTheMac() }
    ) async {
        while !Task.isCancelled {
            if isActive() {
                if isAttended() { await refreshAsApprover() } else { await refresh() }
            }
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
        }
    }

    func refreshAsApprover() async {
        do {
            apply(try await service.remoteAccessAsApprover())
        } catch {
            Self.log.debug("Remote access approver read failed: \(error: error)")
        }
    }

    /// Takes a status as the current one and announces what is new in it.
    private func apply(_ new: TrailRemoteAccessStatus) {
        status = new
        if !new.enabled || (qrSession.map { $0.expiresAt <= Date() } ?? false) { qrSession = nil }
        let waiting = Set(new.pendingRequests.map(\.requestID))
        // What the daemon already counts as shown needs no second call.
        for request in new.pendingRequests where request.shown { shownRequestIDs.insert(request.requestID) }
        for request in new.pendingRequests where announcedRequestIDs.insert(request.requestID).inserted {
            notifier?.requestApproval(request) { [weak self] in
                await self?.markShown(requestID: request.requestID)
            }
        }
        for gone in announcedRequestIDs.subtracting(waiting) {
            notifier?.withdrawApproval(requestID: gone)
        }
        announcedRequestIDs.formIntersection(waiting)
        shownRequestIDs.formIntersection(waiting)
        for pairing in new.recentDirectPairings where announcedPairingIDs.insert(pairing.clientID).inserted {
            notifier?.notifyPaired(deviceName: pairing.deviceName, clientID: pairing.clientID)
            // The QR works once: a device paired by it, so the window is spent.
            qrSession = nil
        }
    }

    /// Tells the daemon the approval for `requestID` is in front of the person at the Mac (the notice
    /// was posted, or the approval window or the Settings row is up), once per request: the device
    /// shows its six-digit code only after this. A failure is logged and not retried (the request
    /// may have ended).
    func markShown(requestID: String) async {
        guard shownRequestIDs.insert(requestID).inserted else { return }
        do {
            apply(try await service.markRemotePairingShown(requestID: requestID))
        } catch {
            Self.log.debug("Marking a pairing request shown failed: \(error: error)")
        }
    }

    /// The first device waiting for the person to allow it.
    var pendingRequest: TrailRemotePairingRequest? { status?.pendingRequests.first }

    /// Reads the state every `interval` until the task is cancelled (Settings closed).
    func watch(interval: Duration = .seconds(1)) async {
        while !Task.isCancelled {
            await refresh()
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
        }
    }

    func refresh() async {
        do {
            apply(try await service.remoteAccess(.status))
        } catch {
            // A failed read keeps the last state on screen; the next tick tries again.
            Self.log.debug("Remote access read failed: \(error: error)")
        }
    }

    func setEnabled(_ enabled: Bool) async {
        guard !isChanging else { return }
        pendingEnabled = enabled
        defer { pendingEnabled = nil }
        await perform(enabled ? .enable : .disable)
    }

    /// Remote access is turning on now.
    var isTurningOn: Bool { pendingEnabled == true }

    /// Remote access is on and macOS denies Trail the Local Network: Trail Remote cannot find this Mac.
    var isLocalNetworkDenied: Bool {
        guard let status, status.enabled, pendingEnabled != false else { return false }
        return status.localNetworkDenied
    }

    /// Opens macOS Privacy & Security, where the person allows Trail on the Local Network again.
    func openLocalNetworkSettings() {
        if !NSWorkspace.shared.open(DevicePairingController.localNetworkSettingsURL) {
            Self.log.debug("Could not open macOS Privacy & Security settings")
        }
    }

    /// Opens the QR window and keeps its URL in memory for the QR view. Only the Desktop asks for
    /// a `qr` secret: the CLI and the MCP open `link` windows that wait for the person's approval.
    func startQRPairing() async {
        guard !isChanging else { return }
        isChanging = true
        defer { isChanging = false }
        do {
            qrSession = try await service.startRemotePairing(kind: .qr)
            await refresh()
        } catch {
            Self.log.error("Pairing QR failed: \(error: error)")
            presentedError = PresentationError.map(error)
        }
    }

    /// Forgets the QR's URL (Settings closed): a later look opens a new window.
    func closeQRPairing() {
        qrSession = nil
    }

    func decide(_ request: TrailRemotePairingRequest, allow: Bool) async {
        await perform(allow ? .allow(requestID: request.requestID) : .refuse(requestID: request.requestID))
    }

    /// Allows or refuses by request id, from a notice. `code` is what the notice showed: the daemon
    /// refuses the decision if it no longer matches the request.
    func decide(requestID: String, allow: Bool, code: String?) async {
        do {
            apply(try await service.decideRemotePairing(requestID: requestID, allow: allow, code: code))
        } catch {
            Self.log.error("Remote pairing decision failed: \(error: error)")
            presentedError = PresentationError.map(error)
        }
    }

    /// Opens the link pairing window "Copy Link" copies from; `nil` (and the error presented) when it fails.
    func startLinkPairing() async -> TrailRemotePairingSession? {
        do {
            return try await service.startRemotePairing(kind: .link)
        } catch {
            Self.log.error("Pairing link failed: \(error: error)")
            presentedError = PresentationError.map(error)
            return nil
        }
    }

    /// Lifts the pause that three refused nearby requests started.
    func resumeNearbyPairing() async {
        do {
            apply(try await service.resumeNearbyPairing())
        } catch {
            Self.log.error("Resuming nearby pairing failed: \(error: error)")
            presentedError = PresentationError.map(error)
        }
    }

    func revoke(_ client: TrailRemoteClient) async {
        await perform(.revoke(clientID: client.clientID))
    }

    /// Forgets the paired client with this id (the pairing notice's Forget). `false` when none matches.
    func revoke(clientID: String) async -> Bool {
        await refresh()
        guard let client = status?.clients.first(where: { $0.clientID == clientID }) else { return false }
        await revoke(client)
        return true
    }

    private func perform(_ action: TrailRemoteAccessAction) async {
        guard !isChanging else { return }
        isChanging = true
        defer { isChanging = false }
        do {
            apply(try await service.remoteAccess(action))
        } catch {
            Self.log.error("Remote access action failed: \(error: error)")
            presentedError = PresentationError.map(error)
        }
    }
}

extension TrailRemotePairingRequest: @retroactive Identifiable {
    public var id: String { requestID }
}
