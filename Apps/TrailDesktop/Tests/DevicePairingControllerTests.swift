import AppKit
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Device pairing controller")
@MainActor
struct DevicePairingControllerTests {
    @Test
    func presentStartsQRAndShowsCode() async {
        let service = PairingServiceSpy()
        let controller = DevicePairingController(service: service)
        await controller.presentPairing()
        defer { controller.dismiss() }

        guard case let .waitingForScan(image, expiresAt) = controller.sheet else {
            Issue.record("Expected the QR code from the ticket")
            return
        }
        #expect(image.isValid)
        #expect(expiresAt == pairingExpiry)
        #expect(await service.startMethods == [.qr])
    }

    @Test
    func topicMovesToConnected() async throws {
        let service = PairingServiceSpy()
        let controller = DevicePairingController(service: service) { _ in "moto g54" }
        await controller.presentPairing()

        await service.publish(pairing(state: .connected, deviceID: "android-device:moto"))
        try await eventually { controller.sheet == .connected(deviceID: "android-device:moto") }
        #expect(controller.deviceName("android-device:moto") == "moto g54")
        #expect(await service.readIDs.isEmpty)
    }

    @Test
    func pairedNotConnectedAsksForAddress() async throws {
        let service = PairingServiceSpy()
        let controller = DevicePairingController(service: service)
        await controller.presentPairing()
        controller.addressText = "192.0.2.5:12345"

        await service.publish(pairing(state: .pairedNotConnected))
        try await eventually { controller.sheet == .needsAddress }
        #expect(controller.addressText.isEmpty)

        controller.addressText = "192.0.2.5:12346"
        await controller.connect()
        // The sheet keeps the id; the name comes from the catalog when the view draws it.
        #expect(controller.sheet == .connected(deviceID: "android-device:moto"))
        #expect(await service.connectedAddresses == ["192.0.2.5:12346"])
    }

    @Test
    func rejectedShowsGuidance() async throws {
        let service = PairingServiceSpy()
        let controller = DevicePairingController(service: service)
        await controller.presentPairing()

        await service.publish(pairing(state: .failed, diagnostic: "pairing_rejected"))
        try await eventually { controller.sheet == .failed(.init(code: "pairing_rejected")) }
    }

    @Test
    func expiredOffersNewCode() async throws {
        let service = PairingServiceSpy()
        let controller = DevicePairingController(service: service)
        await controller.presentPairing()
        defer { controller.dismiss() }

        await service.publish(pairing(state: .expired))
        try await eventually { controller.sheet == .expired }
        await controller.newQRCode()
        #expect(await service.startMethods == [.qr, .qr])
        guard case .waitingForScan = controller.sheet else {
            Issue.record("Expected a new QR code")
            return
        }
    }

    @Test("Closing setup detaches from an in-progress pairing without asking a daemon to cancel it")
    func detachForExit() async {
        let service = PairingServiceSpy()
        let controller = DevicePairingController(service: service)
        await controller.presentPairing()
        let following = controller.detachForExit()
        await following?.value
        await controller.cancel()
        #expect(controller.sheet == nil)
        #expect(await service.cancelledIDs.isEmpty)
    }

    @Test
    func cancelCallsServiceAndCloses() async {
        let service = PairingServiceSpy()
        let controller = DevicePairingController(service: service)
        await controller.presentPairing()
        await controller.cancel()

        #expect(controller.sheet == nil)
        #expect(await service.cancelledIDs == ["pairing-1"])
    }

    @Test
    func qrImageDroppedAfterScan() async throws {
        let service = PairingServiceSpy()
        let controller = DevicePairingController(service: service)
        await controller.presentPairing()
        defer { controller.dismiss() }

        weak var qrImage: AnyObject?
        if case let .waitingForScan(image, _) = controller.sheet {
            qrImage = image
        }
        try #require(qrImage != nil)

        await service.publish(pairing(state: .pairing))
        try await eventually { controller.sheet == .working(.pairing) }
        #expect(qrImage == nil)
    }

    @Test
    func codeTextClearedAfterSubmit() async {
        let service = PairingServiceSpy()
        let controller = DevicePairingController(service: service)
        await controller.presentPairing()
        await controller.select(method: .code)
        defer { controller.dismiss() }

        controller.codeText = " 123456 "
        await controller.submitCode()
        #expect(controller.codeText.isEmpty)
        #expect(await service.startMethods == [.qr, .code])
        #expect(await service.codeWasAccepted)
    }

    @Test
    func deepLinkWithPayloadShowsQR() async {
        let service = PairingServiceSpy()
        let controller = DevicePairingController(service: service)
        await controller.openPairing(id: "existing")
        defer { controller.dismiss() }

        #expect(await service.readIDs == ["existing"])
        #expect(await service.startMethods.isEmpty)
        guard case .waitingForScan = controller.sheet else {
            Issue.record("Expected the QR code of the existing attempt")
            return
        }
    }

    @Test
    func adbRestartSucceedsBackToIdle() async throws {
        let service = PairingServiceSpy()
        let controller = DevicePairingController(service: service)
        controller.restartADBServer()
        #expect(controller.adbRestart == .restarting)
        try await eventually { controller.adbRestart == .idle }
        #expect(await service.restartCount == 1)
    }

    @Test
    func adbRestartFailureShowsFailed() async throws {
        let service = PairingServiceSpy()
        await service.failRestart()
        let controller = DevicePairingController(service: service)
        controller.restartADBServer()
        try await eventually { controller.adbRestart == .failed }
    }

    @Test
    func deepLinkUnknownIDFails() async {
        let service = PairingServiceSpy()
        let controller = DevicePairingController(service: service)
        await controller.openPairing(id: "unknown")

        #expect(controller.sheet == .failed(.init(code: "invalid_argument")))
    }
}

private actor PairingServiceSpy: DesktopDevicePairingServicing {
    private var pairings: [PhysicalDevicePairing] = []
    private var observations: AsyncThrowingStream<DesktopObserved<[PhysicalDevicePairing]>, any Error>.Continuation?
    private(set) var startMethods: [PhysicalDevicePairingMethod] = []
    private(set) var readIDs: [String] = []
    private(set) var cancelledIDs: [String] = []
    private(set) var connectedAddresses: [String] = []
    private(set) var codeWasAccepted = false
    private(set) var restartCount = 0
    private var restartFails = false

    func failRestart() { restartFails = true }

    func restartADBServer() async throws {
        restartCount += 1
        if restartFails { throw TrailClientError(code: .internal, message: "restart failed") }
    }

    func startDevicePairing(
        method: PhysicalDevicePairingMethod,
        code: String?,
        address: String?
    ) async throws -> PhysicalDevicePairingTicket {
        startMethods.append(method)
        codeWasAccepted = code == "123456"
        let id = "pairing-\(startMethods.count)"
        let value = pairing(
            id: id, method: method, state: method == .qr ? .waitingForScan : .discovering
        )
        pairings = [value]
        return ticket(value)
    }

    func devicePairing(id: String) async throws -> PhysicalDevicePairingTicket {
        readIDs.append(id)
        guard id == "existing" else {
            throw TrailClientError(code: .invalidArgument, message: "Unknown pairing")
        }
        let value = pairing(id: id, state: .waitingForScan)
        pairings = [value]
        return ticket(value)
    }

    func cancelDevicePairing(id: String) async throws {
        cancelledIDs.append(id)
    }

    func connectDevice(address: String) async throws -> String? {
        connectedAddresses.append(address)
        return "android-device:moto"
    }

    func observeDevicePairings() async -> AsyncThrowingStream<DesktopObserved<[PhysicalDevicePairing]>, any Error> {
        let (stream, continuation) = AsyncThrowingStream<DesktopObserved<[PhysicalDevicePairing]>, any Error>.makeStream()
        observations = continuation
        continuation.yield(.value(pairings))
        return stream
    }

    func publish(_ pairing: PhysicalDevicePairing) {
        pairings = [pairing]
        observations?.yield(.value(pairings))
    }

    private func ticket(_ pairing: PhysicalDevicePairing) -> PhysicalDevicePairingTicket {
        PhysicalDevicePairingTicket(
            pairing: pairing,
            qrPayload: pairing.method == .qr ? "WIFI:T:ADB;S:Test;P:sample;;" : nil,
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "test")
        )
    }
}

private let pairingExpiry = Date(timeIntervalSince1970: 120)

private func pairing(
    id: String = "pairing-1",
    method: PhysicalDevicePairingMethod = .qr,
    state: PhysicalDevicePairingState,
    deviceID: String? = nil,
    diagnostic: String? = nil
) -> PhysicalDevicePairing {
    PhysicalDevicePairing(
        id: id, platform: .android, method: method, state: state, deviceID: deviceID,
        diagnostic: diagnostic.map { SafeDiagnostic(code: $0, message: "Diagnostic") },
        startedAt: Date(timeIntervalSince1970: 0), expiresAt: pairingExpiry
    )
}

@MainActor
private func eventually(timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if condition() { return }
        await Task.yield()
    }
    struct ConditionDidNotBecomeTrue: Error {}
    throw ConditionDidNotBecomeTrue()
}
