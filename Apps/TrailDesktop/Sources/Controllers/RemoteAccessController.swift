import AppKit
import Foundation
import Observation
import TrailClient
import TrailLogging

/// Remote access to this Mac, app-wide: turning it on and off, pairing an iPhone or iPad,
/// allowing the device that asks, and forgetting paired ones.
///
/// Changes arrive on the local remoteAccess topic. Only a directed approver read supplies
/// the digits. The heartbeat keeps nearby pairing available while the Mac is attended.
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
    /// A nearby request counts as shown only when its code is in the approval window.
    @ObservationIgnored private var shownRequestIDs: Set<String> = []
    /// Direct pairings whose "paired" notice was posted.
    @ObservationIgnored private var announcedPairingIDs: Set<String> = []

    /// The local prompts for requests that still wait. A verified request replaces its code
    /// immediately, even when the window is closed.
    private var prompts: [String: TrailRemotePairingRequest] = [:]
    private var selectedRequestID: String?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var suspended = false

    init(service: any DesktopRemoteAccessServicing, notifier: (any RemotePairingNotifying)? = nil) {
        self.service = service
        self.notifier = notifier
    }

    /// Shorter than the daemon's ten-second approver presence, so one lost read does not drop it.
    static let approverInterval: Duration = .seconds(5)

    /// A presence lease, independent of the observation. Never start the daemon during Quit.
    func approve(
        every interval: Duration = RemoteAccessController.approverInterval,
        isActive: @MainActor () -> Bool,
        isAttended: @MainActor () -> Bool = { MacSessionPresence.isAtTheMac() }
    ) async {
        while !Task.isCancelled {
            if isActive() { await renewPresence(attended: isAttended()) }
            do {
                try await Task.sleep(for: interval)
            } catch {
                Self.log.debug("Pairing approver stopped")
                return
            }
        }
    }

    func renewPresence(attended: Bool) async {
        guard attended else {
            suspend()
            return
        }
        if suspended || needsPrompt {
            await refreshAsApprover()
            return
        }
        do {
            _ = try await service.remoteAccessAsApprover()
        } catch {
            Self.log.debug("Pairing approver presence failed: \(error: error)")
        }
    }

    /// The observation never carries pairing codes. Read them only for new prompts.
    func observe(isAttended: @MainActor () -> Bool = { MacSessionPresence.isAtTheMac() }) async {
        do {
            for try await reading in await service.observeRemoteAccess() {
                try Task.checkCancellation()
                guard isAttended() else {
                    suspend()
                    continue
                }
                switch reading {
                case .value(let snapshot):
                    apply(snapshot)
                case .current, .gap:
                    await refresh()
                case .stale:
                    clearPrompts()
                    continue
                }
                if needsPrompt { await refreshAsApprover() }
            }
        } catch is CancellationError {
            Self.log.debug("Remote access observation cancelled")
        } catch {
            Self.log.debug("Remote access observation failed: \(error: error)")
        }
        clearPrompts()
    }

    private var needsPrompt: Bool {
        status?.pendingRequests.contains { prompts[$0.requestID] == nil } ?? false
    }

    private func suspend() {
        guard !suspended else { return }
        suspended = true
        clearPrompts()
    }

    private func clearPrompts() {
        revision += 1
        status = nil
        prompts.removeAll()
        selectedRequestID = nil
        for id in announcedRequestIDs { notifier?.withdrawApproval(requestID: id) }
        announcedRequestIDs.removeAll()
        shownRequestIDs.removeAll()
    }

    func refreshAsApprover() async {
        do {
            try await update { try await service.remoteAccessAsApprover() }
        } catch {
            Self.log.debug("Remote access approver read failed: \(error: error)")
        }
    }

    /// An observation can retire a request while an earlier read or action is returning.
    private func update(_ read: () async throws -> TrailRemoteAccessStatus) async throws {
        let started = revision
        let result = try await read()
        guard started == revision, !Task.isCancelled else { return }
        apply(result)
    }

    /// Takes a status as the current one and announces what is new in it.
    private func apply(_ new: TrailRemoteAccessStatus) {
        suspended = false
        revision += 1
        status = new
        if !new.enabled || (qrSession.map { $0.expiresAt <= Date() } ?? false) { qrSession = nil }
        let waiting = Set(new.pendingRequests.map(\.requestID))
        prompts = prompts.filter { waiting.contains($0.key) }
        for request in new.pendingRequests {
            let id = request.requestID
            if request.shown { shownRequestIDs.insert(id) }
            if request.isVerifiedNearby || (!request.codeVerified && request.hasDisplayCode) {
                prompts[id] = request
            } else if request.codeVerified || prompts[id]?.kind != request.kind || prompts[id]?.codeVerified == true {
                prompts.removeValue(forKey: id)
            }
            guard let prompt = prompts[id], announcedRequestIDs.insert(id).inserted else { continue }
            notifier?.requestApproval(RemotePairingApprovalNotice(prompt)) { [weak self] in
                await self?.markShown(requestID: id)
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

    /// Only the visible window may acknowledge a nearby request. A code-free notice or
    /// Settings row cannot tell the device to start entry.
    func markShown(requestID: String, inApprovalWindow: Bool = false) async {
        guard let request = prompts[requestID],
              request.kind == .link || (inApprovalWindow && request.hasDisplayCode),
              shownRequestIDs.insert(requestID).inserted else { return }
        do {
            try await update { try await service.markRemotePairingShown(requestID: requestID) }
        } catch {
            shownRequestIDs.remove(requestID)
            Self.log.debug("Marking a pairing request shown failed: \(error: error)")
        }
    }

    var pendingRequest: TrailRemotePairingRequest? {
        if let selectedRequestID, let request = prompts[selectedRequestID] { return request }
        for request in status?.pendingRequests ?? [] {
            if let prompt = prompts[request.requestID] { return prompt }
        }
        return nil
    }

    /// A stale notification must not open a different request.
    func selectPrompt(requestID: String) -> Bool {
        guard prompts[requestID] != nil else { return false }
        selectedRequestID = requestID
        return true
    }

    func refresh() async {
        do {
            try await update { try await service.remoteAccess(.status) }
        } catch {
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

    /// Remote access is on and macOS denies Trail the Local Network: Trail Mobile cannot find this Mac.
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
        if allow, request.kind == .nearby {
            guard request.isVerifiedNearby, prompts[request.requestID]?.isVerifiedNearby == true else { return }
        }
        await perform(allow ? .allow(requestID: request.requestID) : .refuse(requestID: request.requestID))
    }

    /// Allows or refuses by request id, from a notice. `code` is what the notice showed: the daemon
    /// refuses the decision if it no longer matches the request.
    func decide(requestID: String, allow: Bool, code: String?) async {
        if allow {
            guard code != nil else { return }
            if prompts[requestID] == nil { await refreshAsApprover() }
            guard prompts[requestID]?.kind == .link else { return }
        }
        do {
            try await update { try await service.decideRemotePairing(requestID: requestID, allow: allow, code: code) }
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
            try await update { try await service.resumeNearbyPairing() }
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
            try await update { try await service.remoteAccess(action) }
        } catch {
            Self.log.error("Remote access action failed: \(error: error)")
            presentedError = PresentationError.map(error)
        }
    }
}

extension TrailRemotePairingRequest: @retroactive Identifiable {
    public var id: String { requestID }

    var hasDisplayCode: Bool {
        confirmationCode.utf8.count == 6 && confirmationCode.allSatisfy { $0.isASCII && $0.isNumber }
    }

    var isVerifiedNearby: Bool { kind == .nearby && codeVerified && shown && confirmationCode.isEmpty }
}
