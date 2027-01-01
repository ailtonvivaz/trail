import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import OpenAPIRuntime
import OpenAPIURLSession
import TrailCoreAPI
import TrailRemotePairing

/// The REST wire of the shared client code (Trail Mobile and the Mac alike): the operations of the
/// `TrailCoreAPI` slice over its generated client, with the transport, the authorization and the
/// client identity of the endpoint it was made for. The full Mac wire holds one and forwards to it.
struct CoreOpenAPIWire: TrailClientCoreWire, WireResponseValidating {
    /// The URL sessions of one endpoint: ordinary requests, and the lifecycle session whose longer
    /// budget a cold Simulator or Emulator start needs.
    struct Sessions {
        let standard: URLSession
        let lifecycle: URLSession

        init(endpoint: DaemonEndpoint, session: URLSession? = nil) {
            standard = session ?? endpoint.urlSession
            // Starting a cold Simulator/Emulator is intentionally a finite REST operation, but its
            // provider deadline is longer than URLSession.shared's 60-second request timeout. Keep
            // that lifecycle budget isolated so ordinary bootstrap and capability calls still fail
            // fast under their normal transport policy.
            let lifecycleConfiguration = URLSessionConfiguration.ephemeral
            lifecycleConfiguration.timeoutIntervalForRequest = 300
            lifecycleConfiguration.timeoutIntervalForResource = 300
            lifecycle = endpoint.transport?.lifecycle ?? URLSession(configuration: lifecycleConfiguration)
        }
    }

    let api: any TrailCoreAPI.APIProtocol
    let deviceLifecycleAPI: any TrailCoreAPI.APIProtocol
    let requestedProtocol: TrailProtocolVersion

    init(endpoint: DaemonEndpoint, sessions: Sessions? = nil) {
        let sessions = sessions ?? Sessions(endpoint: endpoint)
        requestedProtocol = endpoint.protocolVersion
        let middlewares = endpoint.clientMiddlewares
        api = TrailCoreAPI.Client(
            serverURL: endpoint.baseURL,
            transport: URLSessionTransport(configuration: .init(session: sessions.standard)),
            middlewares: middlewares
        )
        deviceLifecycleAPI = TrailCoreAPI.Client(
            serverURL: endpoint.baseURL,
            transport: URLSessionTransport(configuration: .init(session: sessions.lifecycle)),
            middlewares: middlewares
        )
    }

    init(api: any TrailCoreAPI.APIProtocol, requestedProtocol: TrailProtocolVersion = .current) {
        self.api = api
        deviceLifecycleAPI = api
        self.requestedProtocol = requestedProtocol
    }

    func health() async throws -> DaemonHealth {
        do {
            switch try await api.getHealth(headers: .init(
                xTrailProtocolVersion: requestedProtocol.description
            )) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let health = try GeneratedModelMapper.health(response.body.json)
                try validateMetadata(health.metadata)
                return health
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func startDevice(deviceID: String, coldBoot: Bool) async throws -> DeviceStartReceipt {
        do {
            switch try await deviceLifecycleAPI.startDevice(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID, coldBoot: coldBoot ? true : nil))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let receipt = try GeneratedModelMapper.deviceStart(response.body.json)
                try validateMetadata(receipt.metadata)
                return receipt
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func stopDevice(deviceID: String) async throws -> DeviceStopReceipt {
        do {
            switch try await deviceLifecycleAPI.stopDevice(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let receipt = try GeneratedModelMapper.deviceStop(response.body.json)
                try validateMetadata(receipt.metadata)
                return receipt
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func restartDevice(deviceID: String) async throws -> DeviceRestartReceipt {
        do {
            switch try await deviceLifecycleAPI.restartDevice(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let receipt = try GeneratedModelMapper.deviceRestart(response.body.json)
                try validateMetadata(receipt.metadata)
                return receipt
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func takeOverDevice(deviceID: String) async throws -> DeviceTakeOverReceipt {
        do {
            // The other Trail ends its Session first, which can take as long as a retirement.
            switch try await deviceLifecycleAPI.takeOverDevice(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let receipt = try GeneratedModelMapper.deviceTakeOver(response.body.json)
                try validateMetadata(receipt.metadata)
                return receipt
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func deviceControl(deviceID: String) async throws -> DeviceControlState {
        do {
            switch try await api.getDeviceControl(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let state = try GeneratedModelMapper.deviceControl(response.body.json)
                try validateMetadata(state.metadata)
                return state
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func releaseDeviceControl(deviceID: String) async throws -> DeviceControlReleaseReceipt {
        do {
            switch try await api.releaseDeviceControl(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let receipt = try GeneratedModelMapper.deviceControlRelease(response.body.json)
                try validateMetadata(receipt.metadata)
                return receipt
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func useDevice(deviceID: String) async throws -> DeviceUseReceipt {
        do {
            // The daemon answers when the use is in use or failed, up to its own 60 s deadline.
            switch try await deviceLifecycleAPI.useDevice(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let receipt = try GeneratedModelMapper.deviceUse(response.body.json)
                try validateMetadata(receipt.metadata)
                return receipt
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func releaseDevice(deviceID: String) async throws -> DeviceUseReleaseReceipt {
        do {
            switch try await deviceLifecycleAPI.releaseDevice(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let receipt = try GeneratedModelMapper.deviceUseRelease(response.body.json)
                try validateMetadata(receipt.metadata)
                return receipt
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func deviceFold(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceFoldResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.getDeviceFold(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.deviceFold(response.body.json)
                try validateMetadata(result.metadata)
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func setDeviceRotationLock(
        deviceID: String,
        automatic: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceRotationLockResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.setDeviceRotationLock(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    automatic: automatic
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.deviceRotationLock(response.body.json)
                try validateMetadata(result.metadata)
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func changeDeviceFold(
        deviceID: String,
        target: DeviceFoldTarget,
        orientation: DevicePhysicalOrientation?,
        sweepMilliseconds: Int?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceFoldChangeResult {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        var posture: Components.Schemas.DevicePosture?
        var pose: Components.Schemas.DevicePose?
        var angle: Double?
        switch target {
        case let .posture(value):
            posture = GeneratedModelMapper.devicePosture(value)
        case let .pose(value):
            pose = GeneratedModelMapper.devicePose(value)
        case let .angle(value):
            angle = value
        }
        do {
            switch try await api.changeDeviceFold(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    posture: posture,
                    pose: pose,
                    angleDegrees: angle,
                    orientation: orientation.flatMap {
                        Components.Schemas.DevicePhysicalOrientation(rawValue: $0.rawValue)
                    },
                    sweepMilliseconds: sweepMilliseconds
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.deviceFoldChange(response.body.json)
                try validateMetadata(result.metadata)
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func screenInfo(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ScreenInfo {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.getScreenInfo(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let screenInfo = try GeneratedModelMapper.screenInfo(response.body.json)
                try validateMetadata(screenInfo.metadata)
                guard screenInfo.metadata.protocolVersion == selectedProtocol else {
                    throw protocolMetadataMismatch(
                        header: selectedProtocol,
                        metadata: screenInfo.metadata.protocolVersion
                    )
                }
                return screenInfo
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func resolveDeviceFrame(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceFrame {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.resolveDeviceFrame(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let descriptor = try DeviceFrameWireMapper.descriptor(response.body.json)
                try validateMetadata(descriptor.metadata)
                guard descriptor.metadata.protocolVersion == selectedProtocol else {
                    throw protocolMetadataMismatch(
                        header: selectedProtocol,
                        metadata: descriptor.metadata.protocolVersion
                    )
                }
                try validateResolvedDeviceID(descriptor.deviceID, context: "deviceFrame.resolve")
                return try await materializeDeviceFrame(
                    descriptor,
                    clientKind: generatedKind,
                    clientInstanceID: clientInstanceID
                )
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func resolveDeviceModel(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceModelDescriptor {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.resolveDeviceModel(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let descriptor = try DeviceModelWireMapper.descriptor(response.body.json)
                try validateMetadata(descriptor.metadata)
                guard descriptor.metadata.protocolVersion == selectedProtocol else {
                    throw protocolMetadataMismatch(
                        header: selectedProtocol,
                        metadata: descriptor.metadata.protocolVersion
                    )
                }
                try validateResolvedDeviceID(descriptor.deviceID, context: "deviceModel.resolve")
                return descriptor
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func readDeviceModelChunk(
        _ descriptor: DeviceModelDescriptor,
        offset: Int,
        length: Int,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> Data {
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            guard offset >= 0, offset < descriptor.byteCount,
                  (1 ... DeviceModelWireMapper.maximumChunkBytes).contains(length)
            else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "The device model chunk is out of range."
                )
            }
            switch try await api.readDeviceModelAsset(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: descriptor.deviceID,
                    sha256: descriptor.sha256,
                    offset: Int64(offset),
                    length: length,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                return try await DeviceModelWireMapper.chunk(
                    response,
                    descriptor: descriptor,
                    offset: offset,
                    length: length
                )
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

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
    ) async throws -> ActionReceipt {
        let perceptionProjection: Components.Schemas.PerceptionProjection? = agentEvidence ? .agent : nil
        let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
        do {
            switch try await api.performInputAction(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceId: deviceID,
                    clientKind: generatedKind,
                    clientInstanceId: clientInstanceID,
                    actionId: actionID,
                    action: GeneratedModelMapper.inputAction(action),
                    completion: GeneratedModelMapper.wireCompletionPolicy(completion),
                    perceptionProjection: perceptionProjection,
                    scrollIntoView: scrollIntoView ? true : nil,
                    expectScreenReader: expectScreenReader.map(GeneratedModelMapper.wireScreenReaderExpectation)
                ))
            ) {
            case let .ok(response):
                let selectedProtocol = try validateProtocolHeader(
                    response.headers.xTrailProtocolVersion
                )
                let receipt = try GeneratedModelMapper.actionReceipt(response.body.json)
                try validateMetadata(receipt.metadata)
                try validatePerceptionProjection(
                    receipt.synchronization?.terminalSnapshot,
                    requested: perceptionProjection
                )
                guard receipt.metadata.protocolVersion == selectedProtocol,
                      receipt.actionID == actionID
                else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The daemon returned an Input receipt for a different request."
                    )
                }
                return receipt
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func submitRemotePairing(
        sessionID: String,
        secret: String,
        deviceName: String,
        deviceModel: String,
        signingRequestDER: Data
    ) async throws -> TrailRemotePairingTicket {
        do {
            switch try await api.submitRemotePairing(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    sessionId: sessionID,
                    secret: secret,
                    deviceName: deviceName,
                    deviceModel: deviceModel,
                    signingRequest: signingRequestDER.base64EncodedString()
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return TrailRemotePairingTicket(
                    requestID: body.requestId,
                    confirmationCode: body.confirmationCode,
                    kind: body.kind.flatMap { TrailRemotePairingKind(rawValue: $0.rawValue) } ?? .link
                )
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func submitNearbyPairing(
        deviceName: String,
        deviceModel: String,
        signingRequestDER: Data
    ) async throws -> TrailNearbyPairingTicket {
        try requireNearbyCodeEntry()
        do {
            switch try await api.submitNearbyPairing(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(
                    deviceName: deviceName,
                    deviceModel: deviceModel,
                    signingRequest: signingRequestDER.base64EncodedString(),
                    codeEntry: true
                ))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                guard body.codeEntry == true else { throw Self.nearbyUnsupported }
                guard !body.requestId.isEmpty,
                      let commitment = Data(base64Encoded: body.commitment),
                      commitment.count == TrailRemotePairingSAS.fingerprintLength
                else { throw TrailClientError(code: .protocolMismatch, message: "The computer's commitment is malformed.") }
                return TrailNearbyPairingTicket(
                    requestID: body.requestId,
                    daemonID: body.daemonId,
                    macName: body.macName,
                    commitment: commitment,
                    expiresAt: body.expiresAt
                )
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch let error as TrailClientError where error.code == .protocolMismatch
            && error.details.contains(where: { $0.key == "received" }) {
            throw Self.nearbyUnsupported
        } catch {
            throw normalize(error)
        }
    }

    func revealNearbyPairing(requestID: String, deviceNonce: Data) async throws {
        try requireNearbyCodeEntry()
        do {
            switch try await api.revealNearbyPairing(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(requestId: requestID, deviceNonce: deviceNonce.base64EncodedString()))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                guard body.macNonce == nil else { throw Self.nearbyUnsupported }
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    private static var nearbyUnsupported: TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The computer does not support nearby code entry.",
            details: [.init(key: "reason", value: "pairing_nearby_unsupported")]
        )
    }

    private func requireNearbyCodeEntry() throws {
        guard requestedProtocol.major == 0, requestedProtocol.minor >= 12 else { throw Self.nearbyUnsupported }
    }

    func updateNearbyPairing(
        requestID: String,
        operation: TrailNearbyPairingOperation
    ) async throws -> TrailRemotePairingOutcome {
        try requireNearbyCodeEntry()
        let request: Components.Schemas.RemoteNearbyPairingUpdate
        let client: any TrailCoreAPI.APIProtocol
        switch operation {
        case let .verify(code):
            guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else {
                throw TrailClientError(code: .invalidArgument, message: "A pairing code requires six digits.")
            }
            request = .init(requestId: requestID, operation: .verify, code: code)
            client = api
        case .cancel:
            request = .init(requestId: requestID, operation: .cancel)
            client = api
        case let .wait(shown, verified):
            request = .init(requestId: requestID, operation: .wait, afterShown: shown, afterVerified: verified)
            // The request can wait for the full approval window on the Mac.
            client = deviceLifecycleAPI
        case .status:
            request = .init(requestId: requestID, operation: .status)
            client = api
        }
        do {
            switch try await client.updateNearbyPairing(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(request)
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                return try Self.nearbyOutcome(body, requestID: requestID)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            // Never surface an echoed input, even in a malformed header or an error detail.
            let failure = normalize(error)
            let reasons: Set<String> = [
                "pairing_code_mismatch", "pairing_rate_limited", "pairing_code_not_ready",
                "pairing_nearby_paused", "pairing_nearby_unsupported", "not_listed",
            ]
            throw TrailClientError(
                code: failure.code,
                message: "The nearby pairing request could not be updated.",
                details: failure.details.filter { $0.key == "reason" && reasons.contains($0.value) }
            )
        }
    }

    private static func nearbyOutcome(
        _ body: Components.Schemas.RemotePairingOutcome,
        requestID: String
    ) throws -> TrailRemotePairingOutcome {
        let invalid = TrailClientError(code: .protocolMismatch, message: "Unexpected nearby pairing response.")
        guard body.requestId == requestID,
              let state = TrailRemotePairingOutcome.State(rawValue: body.state.rawValue),
              let shown = body.shown, let verified = body.codeVerified, let exhausted = body.attemptsExhausted,
              !verified || shown, !exhausted || state == .refused
        else { throw invalid }
        var nonce: Data?
        if verified && (state == .pending || state == .allowed) {
            guard let encoded = body.macNonce, let decoded = Data(base64Encoded: encoded),
                  decoded.count == TrailRemotePairingSAS.nonceLength else { throw invalid }
            nonce = decoded
        } else if body.macNonce != nil {
            throw invalid
        }
        var certificate: Data?
        if state == .allowed {
            guard verified, let id = body.clientId, !id.isEmpty,
                  let encoded = body.certificate, let decoded = Data(base64Encoded: encoded), !decoded.isEmpty
            else { throw invalid }
            certificate = decoded
        } else if body.certificate != nil || body.clientId != nil {
            throw invalid
        }
        return TrailRemotePairingOutcome(
            requestID: requestID,
            state: state,
            clientID: body.clientId,
            certificateDER: certificate,
            shown: shown,
            codeVerified: verified,
            attemptsExhausted: exhausted,
            macNonce: nonce
        )
    }

    func readRemotePairing(requestID: String) async throws -> TrailRemotePairingOutcome {
        do {
            switch try await api.readRemotePairing(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(requestId: requestID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                guard let state = TrailRemotePairingOutcome.State(rawValue: body.state.rawValue) else {
                    throw TrailClientError(code: .protocolMismatch, message: "Unknown pairing state.")
                }
                var certificate: Data?
                if let encoded = body.certificate {
                    guard let decoded = Data(base64Encoded: encoded) else {
                        throw TrailClientError(code: .protocolMismatch, message: "The issued certificate is not base64.")
                    }
                    certificate = decoded
                }
                return TrailRemotePairingOutcome(
                    requestID: body.requestId,
                    state: state,
                    clientID: body.clientId,
                    certificateDER: certificate,
                    shown: body.shown ?? true
                )
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func renewRemoteClientCertificate() async throws -> TrailRemoteClientCertificate {
        do {
            switch try await api.renewRemoteClientCertificate(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let body = try response.body.json
                try validateMetadata(GeneratedModelMapper.metadata(body.metadata))
                guard let certificate = Data(base64Encoded: body.certificate) else {
                    throw TrailClientError(code: .protocolMismatch, message: "The renewed certificate is not base64.")
                }
                return TrailRemoteClientCertificate(certificateDER: certificate, expiresAt: body.expiresAt)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    /// Waits for the device's network route (over 15 s when it fails), longer than a paired
    /// remote client's ordinary request timeout: it goes through the lifecycle session, as
    /// `connectPhysicalDevice` does, so the client gets the daemon's diagnostic, not a timeout.
    func useDeviceOverWifi(deviceID: String) async throws -> PhysicalDeviceConnectionResult {
        do {
            switch try await deviceLifecycleAPI.useDeviceOverWifi(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description),
                body: .json(.init(deviceId: deviceID))
            ) {
            case let .ok(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                let result = try GeneratedModelMapper.physicalDeviceConnection(response.body.json)
                try validateMetadata(result.metadata)
                return result
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    func restartADBServer() async throws {
        do {
            switch try await api.restartADBServer(
                headers: .init(xTrailProtocolVersion: requestedProtocol.description)
            ) {
            case let .noContent(response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
            case let .default(_, response):
                try validateProtocolHeader(response.headers.xTrailProtocolVersion)
                throw GeneratedModelMapper.clientError(try response.body.json.error)
            }
        } catch {
            throw normalize(error)
        }
    }

    private func materializeDeviceFrame(
        _ descriptor: DeviceFrameWireDescriptor,
        clientKind: Components.Schemas.ClientKind,
        clientInstanceID: String
    ) async throws -> DeviceFrame {
        var assets = Array<Data?>(repeating: nil, count: descriptor.layers.count)
        var nextIndex = 0
        let maximumConcurrentDownloads = min(3, descriptor.layers.count)

        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for index in 0 ..< maximumConcurrentDownloads {
                let layer = descriptor.layers[index]
                group.addTask { [self] in
                    let data = try await readDeviceFrameAsset(
                        layer,
                        deviceID: descriptor.deviceID,
                        revision: descriptor.revision,
                        clientKind: clientKind,
                        clientInstanceID: clientInstanceID
                    )
                    return (index, data)
                }
            }
            nextIndex = maximumConcurrentDownloads
            while let (index, data) = try await group.next() {
                assets[index] = data
                guard nextIndex < descriptor.layers.count else { continue }
                let nextLayer = descriptor.layers[nextIndex]
                let nextTaskIndex = nextIndex
                nextIndex += 1
                group.addTask { [self] in
                    let nextData = try await readDeviceFrameAsset(
                        nextLayer,
                        deviceID: descriptor.deviceID,
                        revision: descriptor.revision,
                        clientKind: clientKind,
                        clientInstanceID: clientInstanceID
                    )
                    return (nextTaskIndex, nextData)
                }
            }
        }

        let completeAssets = try assets.enumerated().map { index, asset -> Data in
            guard let asset else {
                throw TrailClientError(
                    code: .protocolMismatch,
                    message: "The daemon omitted a device frame layer.",
                    details: [.init(key: "index", value: String(index))]
                )
            }
            return asset
        }
        return try DeviceFrameWireMapper.materialize(descriptor, assets: completeAssets)
    }

    private func readDeviceFrameAsset(
        _ layer: DeviceFrameWireDescriptor.Layer,
        deviceID: String,
        revision: String,
        clientKind: Components.Schemas.ClientKind,
        clientInstanceID: String
    ) async throws -> Data {
        switch try await api.readDeviceFrameAsset(
            headers: .init(xTrailProtocolVersion: requestedProtocol.description),
            body: .json(.init(
                deviceId: deviceID,
                revision: revision,
                sha256: layer.sha256,
                clientKind: clientKind,
                clientInstanceId: clientInstanceID
            ))
        ) {
        case let .ok(response):
            try validateProtocolHeader(response.headers.xTrailProtocolVersion)
            return try await DeviceFrameWireMapper.asset(
                response,
                expected: layer,
                deviceID: deviceID,
                revision: revision
            )
        case let .default(_, response):
            try validateProtocolHeader(response.headers.xTrailProtocolVersion)
            throw GeneratedModelMapper.clientError(try response.body.json.error)
        }
    }
}
