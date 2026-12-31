import Foundation

/// What the shared client code needs from a daemon over REST: the operations of the `TrailCoreAPI`
/// slice (health, the device lifecycle and use, screen info, fold, rotation lock, input, the device
/// frame and model, the Wi-Fi and ADB helpers) and the pairing of a remote client. `CoreOpenAPIWire`
/// is the one implementation; the Mac's `TrailClientWire` adds the rest.
protocol TrailClientCoreWire: Sendable {
    /// Input with the screen reader expectation. The default routes to the
    /// older entry points and refuses an expectation it cannot carry.
    func performInput(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        actionID: String,
        action: InputAction,
        completion: InputCompletionPolicy,
        scrollIntoView: Bool,
        expectScreenReader: ScreenReaderExpectation?,
        agentEvidence: Bool
    ) async throws -> ActionReceipt
    func health() async throws -> DaemonHealth
    func submitRemotePairing(
        sessionID: String,
        secret: String,
        deviceName: String,
        deviceModel: String,
        signingRequestDER: Data
    ) async throws -> TrailRemotePairingTicket
    func submitNearbyPairing(
        deviceName: String,
        deviceModel: String,
        signingRequestDER: Data
    ) async throws -> TrailNearbyPairingTicket
    func revealNearbyPairing(requestID: String, deviceNonce: Data) async throws
    func updateNearbyPairing(
        requestID: String, operation: TrailNearbyPairingOperation
    ) async throws -> TrailRemotePairingOutcome
    func readRemotePairing(requestID: String) async throws -> TrailRemotePairingOutcome
    func renewRemoteClientCertificate() async throws -> TrailRemoteClientCertificate
    func startDevice(deviceID: String, coldBoot: Bool) async throws -> DeviceStartReceipt
    func stopDevice(deviceID: String) async throws -> DeviceStopReceipt
    func restartDevice(deviceID: String) async throws -> DeviceRestartReceipt
    func takeOverDevice(deviceID: String) async throws -> DeviceTakeOverReceipt
    func deviceControl(deviceID: String) async throws -> DeviceControlState
    func releaseDeviceControl(deviceID: String) async throws -> DeviceControlReleaseReceipt
    func useDevice(deviceID: String) async throws -> DeviceUseReceipt
    func releaseDevice(deviceID: String) async throws -> DeviceUseReleaseReceipt
    func deviceFold(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceFoldResult
    func changeDeviceFold(
        deviceID: String,
        target: DeviceFoldTarget,
        orientation: DevicePhysicalOrientation?,
        sweepMilliseconds: Int?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceFoldChangeResult
    func setDeviceRotationLock(
        deviceID: String,
        automatic: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceRotationLockResult
    func useDeviceOverWifi(deviceID: String) async throws -> PhysicalDeviceConnectionResult
    func restartADBServer() async throws
    func screenInfo(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ScreenInfo
    func resolveDeviceFrame(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceFrame
    func resolveDeviceModel(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceModelDescriptor
    func readDeviceModelChunk(
        _ descriptor: DeviceModelDescriptor,
        offset: Int,
        length: Int,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> Data
}

extension TrailClientCoreWire {
    func startDevice(deviceID _: String, coldBoot _: Bool) async throws -> DeviceStartReceipt {
        throw TrailClientError(
            code: .internal,
            message: "No device start operation was configured."
        )
    }

    func stopDevice(deviceID _: String) async throws -> DeviceStopReceipt {
        throw TrailClientError(
            code: .internal,
            message: "No device stop operation was configured."
        )
    }

    func restartDevice(deviceID _: String) async throws -> DeviceRestartReceipt {
        throw TrailClientError(
            code: .internal,
            message: "No device restart operation was configured."
        )
    }

    func takeOverDevice(deviceID _: String) async throws -> DeviceTakeOverReceipt {
        throw TrailClientError(
            code: .internal,
            message: "No device take over operation was configured."
        )
    }

    func deviceControl(deviceID _: String) async throws -> DeviceControlState {
        throw TrailClientError(
            code: .internal,
            message: "No device control read operation was configured."
        )
    }

    func releaseDeviceControl(deviceID _: String) async throws -> DeviceControlReleaseReceipt {
        throw TrailClientError(
            code: .internal,
            message: "No device control release operation was configured."
        )
    }

    func resolveDeviceFrame(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> DeviceFrame {
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "Device frame output is unavailable."
        )
    }

    func resolveDeviceModel(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> DeviceModelDescriptor {
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "Device models are unavailable."
        )
    }

    func readDeviceModelChunk(
        _: DeviceModelDescriptor,
        offset _: Int,
        length _: Int,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> Data {
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "Device model assets are unavailable."
        )
    }

    func submitNearbyPairing(
        deviceName _: String,
        deviceModel _: String,
        signingRequestDER _: Data
    ) async throws -> TrailNearbyPairingTicket { throw remoteAccessUnavailable() }

    func revealNearbyPairing(requestID _: String, deviceNonce _: Data) async throws {
        throw remoteAccessUnavailable()
    }

    func updateNearbyPairing(
        requestID _: String, operation _: TrailNearbyPairingOperation
    ) async throws -> TrailRemotePairingOutcome {
        throw remoteAccessUnavailable()
    }

    func submitRemotePairing(
        sessionID _: String,
        secret _: String,
        deviceName _: String,
        deviceModel _: String,
        signingRequestDER _: Data
    ) async throws -> TrailRemotePairingTicket { throw remoteAccessUnavailable() }

    func readRemotePairing(requestID _: String) async throws -> TrailRemotePairingOutcome {
        throw remoteAccessUnavailable()
    }

    func renewRemoteClientCertificate() async throws -> TrailRemoteClientCertificate {
        throw remoteAccessUnavailable()
    }

    func useDeviceOverWifi(deviceID _: String) async throws -> PhysicalDeviceConnectionResult {
        throw devicePairingUnavailable()
    }

    func restartADBServer() async throws { throw devicePairingUnavailable() }

    func remoteAccessUnavailable() -> TrailClientError {
        TrailClientError(
            code: .internal,
            message: "This client wire does not implement remote access."
        )
    }

    func devicePairingUnavailable() -> TrailClientError {
        TrailClientError(
            code: .internal,
            message: "This client wire does not implement physical device pairing."
        )
    }
}

/// Makes the wire of one daemon endpoint. The system factory builds the REST client; tests inject fakes.
protocol TrailClientCoreWireFactory: Sendable {
    func makeCoreClient(for endpoint: DaemonEndpoint) -> any TrailClientCoreWire
}

struct SystemTrailClientCoreWireFactory: TrailClientCoreWireFactory {
    func makeCoreClient(for endpoint: DaemonEndpoint) -> any TrailClientCoreWire {
        CoreOpenAPIWire(endpoint: endpoint)
    }
}
