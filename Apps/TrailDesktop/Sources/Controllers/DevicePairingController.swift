import AppKit
import Observation
import TrailAppUI
import TrailClient
import TrailLogging
import TrailMirror

enum ADBRestartState: Equatable {
    case idle, restarting, failed
}

@MainActor
@Observable
final class DevicePairingController {
    private(set) var sheet: DesktopPairingSheetState?
    private(set) var method: PhysicalDevicePairingMethod = .qr
    private(set) var isADBLocalNetworkBlocked = false
    private(set) var isADBServerRestartOffered = false
    private(set) var adbRestart: ADBRestartState = .idle
    private(set) var preparingDevices: Set<String> = []
    var preparationError: LocalizedStringResource?
    var codeText = ""
    var addressText = ""

    @ObservationIgnored var deviceName: @MainActor (String) -> String?
    private let service: (any DesktopDevicePairingServicing)?
    @ObservationIgnored private var followTask: Task<Void, Never>?
    @ObservationIgnored private var requestID = UUID()
    @ObservationIgnored private var activePairingID: String?
    @ObservationIgnored private var exiting = false
    @ObservationIgnored private var linkID: String?
    @ObservationIgnored private var addressConnectionFailed = false
    @ObservationIgnored private var pendingPairingRecovery: UUID?

    init(
        service: (any DesktopDevicePairingServicing)?,
        deviceName: @escaping @MainActor (String) -> String? = { _ in nil }
    ) {
        self.service = service
        self.deviceName = deviceName
    }

    func presentPairing() async {
        guard sheet == nil else { return }
        await choose(.qr)
    }

    func select(method: PhysicalDevicePairingMethod) async {
        guard sheet != nil, self.method != method else { return }
        await choose(method)
    }

    func openPairing(id: String) async {
        guard linkID != id, activePairingID != id else { return }
        let request = replaceAttempt()
        linkID = id
        sheet = .choosing(method)
        guard let service else {
            sheet = .failed(.init(code: "unknown"))
            return
        }
        do {
            let ticket = try await service.devicePairing(id: id)
            guard requestID == request else { return }
            method = ticket.pairing.method
            try accept(ticket, using: service, request: request)
        } catch {
            fail(error, request: request)
        }
    }

    func submitCode() async {
        guard sheet == .enteringCode else { return }
        let code = codeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        codeText = ""
        sheet = .working(address == nil ? .discovering : .pairing)
        await start(.code, code: code, address: address, request: requestID)
    }

    func connect() async {
        guard sheet == .needsAddress, let address, let service else { return }
        let request = requestID
        sheet = .working(.connecting)
        do {
            let id = try await service.connectDevice(address: address)
            guard requestID == request else { return }
            sheet = .connected(deviceID: id)
        } catch {
            guard requestID == request else { return }
            addressConnectionFailed = true
            fail(error, request: request)
        }
    }

    func retry() async {
        guard case .failed = sheet else { return }
        if addressConnectionFailed {
            addressConnectionFailed = false
            sheet = .needsAddress
        } else {
            await choose(method)
        }
    }

    func newQRCode() async {
        guard sheet != nil else { return }
        await choose(.qr)
    }

    func cancel() async {
        guard let id = close(), let service else { return }
        await Self.cancelAttempt(id, using: service)
    }

    /// Stop observing without issuing a cancellation that could start a daemon during exit.
    func detachForExit() -> Task<Void, Never>? {
        exiting = true
        let pending = followTask
        _ = close()
        return pending
    }

    func dismiss() {
        guard let id = close(), let service else { return }
        Task { await Self.cancelAttempt(id, using: service) }
    }

    func observeADBLocalNetwork() async {
        guard let service else { return }
        do {
            for try await reading in await service.observeADBLocalNetwork() {
                try Task.checkCancellation()
                if case let .value(blocked) = reading {
                    isADBLocalNetworkBlocked = blocked
                }
            }
        } catch is CancellationError {
            DesktopLog.runtime.debug("Stopped observing ADB Local Network access")
        } catch {
            isADBLocalNetworkBlocked = false
            DesktopLog.runtime.debug("ADB Local Network observation failed: \(error: error)")
        }
    }

    func observeADBServerRestartOffered() async {
        guard let service else { return }
        do {
            for try await reading in await service.observeADBServerRestartOffered() {
                try Task.checkCancellation()
                if case let .value(offered) = reading {
                    isADBServerRestartOffered = offered
                }
            }
        } catch is CancellationError {
            DesktopLog.runtime.debug("Stopped observing the adb server restart offer")
        } catch {
            isADBServerRestartOffered = false
            DesktopLog.runtime.debug("adb server restart offer observation failed: \(error: error)")
        }
    }

    /// Only a click starts preparation. The new check arrives on hostReadiness.
    func prepareDevice(_ deviceID: String) {
        guard let service, preparingDevices.insert(deviceID).inserted else { return }
        preparationError = nil
        Task {
            defer { preparingDevices.remove(deviceID) }
            do {
                try await service.prepareDevice(deviceID: deviceID)
            } catch {
                DesktopLog.runtime.debug("Could not prepare the device: \(error: error)")
                let reason = (error as? TrailClientError)?.details.first { $0.key == "reason" }?.value
                preparationError = switch reason {
                case "xcode_required": "device.prepare.xcode_required"
                case "ddi_mount_failed", "ddi_prepare_timeout": "device.prepare.failed"
                case "ddi_prerequisites_unknown", "ddi_status_unreadable": "device.prepare.check"
                default: PhysicalDeviceGuidance(code: reason, isAndroid: false)?.detail
                    ?? TrailErrorWording.message(for: error)
                }
            }
        }
    }

    /// The click is the person's consent. Success leaves `idle`; the offer topic flips by itself.
    func restartADBServer() {
        guard let service, adbRestart != .restarting else { return }
        adbRestart = .restarting
        Task {
            do {
                try await service.restartADBServer()
                adbRestart = .idle
            } catch {
                let code = (error as? TrailClientError)?.code.rawValue ?? String(describing: type(of: error))
                DesktopLog.runtime.debug("Could not restart the adb server code=\(code, privacy: .private)")
                adbRestart = .failed
            }
        }
    }

    /// macOS Privacy & Security, where Local Network lives (no deeper link opens that pane).
    static let localNetworkSettingsURL = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension")!

    func openLocalNetworkSettings() {
        if NSWorkspace.shared.open(Self.localNetworkSettingsURL) {
            if case let .failed(guidance) = sheet, guidance.action == .openLocalNetworkSettings {
                pendingPairingRecovery = requestID
            }
        } else {
            DesktopLog.runtime.debug("Could not open macOS Privacy & Security settings")
        }
    }

    func resumePairingAfterSettings() async {
        let request = pendingPairingRecovery
        pendingPairingRecovery = nil
        guard request == requestID, case let .failed(guidance) = sheet,
              guidance.action == .openLocalNetworkSettings else { return }
        let reconnectAddress = addressConnectionFailed
        await retry()
        if reconnectAddress { await connect() }
    }

    private var address: String? {
        let trimmed = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func choose(_ method: PhysicalDevicePairingMethod) async {
        let request = replaceAttempt()
        self.method = method
        switch method {
        case .qr:
            sheet = .choosing(.qr)
            await start(.qr, code: nil, address: nil, request: request)
        case .code:
            sheet = .enteringCode
        }
    }

    private func start(
        _ method: PhysicalDevicePairingMethod,
        code: String?,
        address: String?,
        request: UUID
    ) async {
        guard let service else {
            sheet = .failed(.init(code: "unknown"))
            return
        }
        do {
            let ticket = try await service.startDevicePairing(method: method, code: code, address: address)
            guard requestID == request else {
                // A method change or dismissal can overtake creation of the daemon attempt.
                if !exiting, !ticket.pairing.state.isTerminal {
                    await Self.cancelAttempt(ticket.pairing.id, using: service)
                }
                return
            }
            try accept(ticket, using: service, request: request)
        } catch {
            fail(error, request: request)
        }
    }

    private func accept(
        _ ticket: PhysicalDevicePairingTicket,
        using service: any DesktopDevicePairingServicing,
        request: UUID
    ) throws {
        let pairing = ticket.pairing
        activePairingID = pairing.state.isTerminal ? nil : pairing.id
        if pairing.state == .waitingForScan {
            guard let payload = ticket.qrPayload else {
                throw PhysicalDevicePairingQRCode.Failure.emptyPayload
            }
            let data = try PhysicalDevicePairingQRCode(payload: payload).pngData(scale: 8)
            guard let image = NSImage(data: data) else {
                throw PhysicalDevicePairingQRCode.Failure.generationFailed
            }
            sheet = .waitingForScan(qr: image, expiresAt: pairing.expiresAt)
        } else {
            apply(pairing)
        }

        // The first value is a snapshot, so it also covers changes made between the ticket
        // response and subscribing. Later values come from the same observation channel.
        guard !pairing.state.isTerminal else { return }
        let id = pairing.id
        followTask = Task { [weak self] in
            do {
                let observations = await service.observeDevicePairings()
                for try await observed in observations {
                    try Task.checkCancellation()
                    guard let self, requestID == request else { return }
                    if case let .value(pairings) = observed {
                        receive(pairings, id: id)
                    }
                }
                guard !Task.isCancelled, let self, requestID == request, activePairingID == id else { return }
                DesktopLog.runtime.debug("Android pairing observation ended. pairing=\(id, privacy: .id)")
                sheet = .failed(.init(code: "unknown"))
            } catch is CancellationError {
                DesktopLog.runtime.debug("Stopped observing Android pairing. pairing=\(id, privacy: .id)")
            } catch {
                self?.fail(error, request: request)
            }
        }
    }

    private func receive(_ pairings: [PhysicalDevicePairing], id: String) {
        guard activePairingID == id else { return }
        if let pairing = pairings.first(where: { $0.id == id }) {
            apply(pairing)
        } else {
            // The runtime keeps terminal attempts briefly. After a reconnect they may
            // already have left the snapshot, and the old QR must no longer be offered.
            stopFollowing()
            sheet = method == .qr ? .expired : .failed(.init(code: "unknown"))
        }
    }

    private func apply(_ pairing: PhysicalDevicePairing) {
        if pairing.state.isTerminal { stopFollowing() }
        switch pairing.state {
        case .waitingForScan:
            break // The push is deliberately secret-free. Keep the image from the ticket.
        case .discovering, .pairing, .paired, .connecting:
            sheet = .working(pairing.state)
        case .pairedNotConnected:
            addressText = "" // This is the connection port, not the pairing port.
            sheet = .needsAddress
        case .connected:
            sheet = .connected(deviceID: pairing.deviceID)
        case .failed:
            sheet = .failed(.init(code: pairing.diagnostic?.code ?? "unknown"))
        case .expired:
            sheet = .expired
        case .cancelled:
            _ = close()
        }
    }

    private func fail(_ error: any Error, request: UUID) {
        let code = (error as? TrailClientError)?.code.rawValue ?? String(describing: type(of: error))
        DesktopLog.runtime.debug("Android pairing operation failed code=\(code, privacy: .private)")
        guard requestID == request else { return }
        sheet = .failed(.from(error))
    }

    private func close() -> String? {
        let id = activePairingID
        stopFollowing()
        requestID = UUID()
        linkID = nil
        addressConnectionFailed = false
        codeText = ""
        addressText = ""
        sheet = nil
        return id
    }

    private func replaceAttempt() -> UUID {
        if let id = close(), let service {
            Task { await Self.cancelAttempt(id, using: service) }
        }
        return requestID
    }

    private func stopFollowing() {
        followTask?.cancel()
        followTask = nil
        activePairingID = nil
    }

    private static func cancelAttempt(_ id: String, using service: any DesktopDevicePairingServicing) async {
        do {
            try await service.cancelDevicePairing(id: id)
        } catch {
            let code = (error as? TrailClientError)?.code.rawValue ?? String(describing: type(of: error))
            DesktopLog.runtime.debug("Could not cancel Android pairing. pairing=\(id, privacy: .id) code=\(code, privacy: .private)")
        }
    }
}
