import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient known-devices wire (protocol 1.92)")
struct TrailClientKnownDevicesWireTests {
    private static let metadata = Components.Schemas.ResponseMetadata(
        protocolVersion: .init(
            major: Int(TrailProtocolVersion.current.major),
            minor: Int(TrailProtocolVersion.current.minor)
        ),
        correlationId: "corr-known-devices"
    )

    @Test("A disconnected physical device maps with its presence, memory, last seen and display state")
    func disconnectedDeviceMaps() throws {
        let response = Components.Schemas.DeviceListResponse(
            devices: [
                .init(
                    deviceId: "ios-device:00008150-0001",
                    reference: "a1b2c3d4",
                    platform: .ios,
                    environment: .physical,
                    name: "Test iPhone",
                    runtime: "iOS 27.1",
                    observedState: .unavailable,
                    sessionReadiness: .notProbed,
                    diagnostic: .init(code: "device_disconnected", message: "The device is no longer connected."),
                    presence: Components.Schemas.DevicePresence.disconnected,
                    known: true,
                    lastSeenMilliseconds: 1_795_400_000_000,
                    lastTransport: Components.Schemas.DeviceTransport.network,
                    displayState: Components.Schemas.DeviceDisplayState.disconnected,
                    observedMonotonicNanoseconds: 0
                ),
                .init(
                    deviceId: "ios-simulator:sim",
                    reference: "e5f6a7b8",
                    platform: .ios,
                    environment: .simulator,
                    name: "Test Sim",
                    runtime: "iOS 27.0",
                    observedState: .started,
                    sessionReadiness: .ready,
                    known: true,
                    displayState: Components.Schemas.DeviceDisplayState.on,
                    observedMonotonicNanoseconds: 1
                ),
            ],
            diagnostics: [],
            metadata: Self.metadata
        )

        let list = try GeneratedModelMapper.deviceList(response)

        let phone = try #require(list.devices.first)
        #expect(phone.presence == .disconnected)
        #expect(phone.physicalConnection == nil)
        #expect(phone.isKnown)
        #expect(phone.lastSeenMilliseconds == 1_795_400_000_000)
        #expect(phone.lastTransport == .network)
        #expect(phone.displayState == .disconnected)
        let simulator = try #require(list.devices.last)
        #expect(simulator.presence == nil)
        #expect(simulator.displayState == .on)
    }

    @Test("A device without the known-device fields reads them as absent")
    func absentFieldsReadAsAbsent() throws {
        let response = Components.Schemas.DeviceListResponse(
            devices: [
                .init(
                    deviceId: "ios-simulator:sim",
                    reference: "e5f6a7b8",
                    platform: .ios,
                    environment: .simulator,
                    name: "Test Sim",
                    runtime: "iOS 27.0",
                    observedState: .started,
                    sessionReadiness: .ready,
                    observedMonotonicNanoseconds: 1
                ),
            ],
            diagnostics: [],
            metadata: Self.metadata
        )
        let device = try #require(GeneratedModelMapper.deviceList(response).devices.first)
        #expect(device.displayState == nil)
        #expect(device.presence == nil)
        #expect(!device.isKnown)
    }

    @Test("Prepare sends the current protocol and maps the receipt")
    func prepareMapsRequestAndReceipt() async throws {
        let api = DeviceForgetAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let receipt = try await wire.prepareDevice(deviceID: "ios-device:00008150-0001", confirm: true)

        let input = try #require(await api.recordedPrepareInput())
        #expect(input.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        let body: Components.Schemas.DevicePrepareRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.confirm == true)
        #expect(body.deviceId == "ios-device:00008150-0001")
        #expect(receipt.deviceID == "ios-device:00008150-0001")
        #expect(receipt.metadata.protocolVersion == .current)
    }

    @Test("Forget sends the current protocol and maps the receipt")
    func forgetMapsRequestAndReceipt() async throws {
        let api = DeviceForgetAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let receipt = try await wire.forgetDevice(deviceID: "ios-device:00008150-0001")

        let input = try #require(await api.recordedInput())
        #expect(input.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        let body: Components.Schemas.DeviceForgetRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.deviceId == "ios-device:00008150-0001")
        #expect(receipt.deviceID == "ios-device:00008150-0001")
        #expect(receipt.metadata.protocolVersion == .current)
    }

    @Test("Delete sends the current protocol and maps the receipt")
    func deleteMapsRequestAndReceipt() async throws {
        let api = DeviceForgetAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let receipt = try await wire.deleteDevice(deviceID: "ios-simulator:SIM-0001")

        let input = try #require(await api.recordedDeleteInput())
        #expect(input.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        let body: Components.Schemas.DeviceDeleteRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.deviceId == "ios-simulator:SIM-0001")
        #expect(receipt.deviceID == "ios-simulator:SIM-0001")
        #expect(receipt.metadata.protocolVersion == .current)
    }

    @Test("device_in_use_by_this_trail crosses the wire unchanged")
    func inUseByThisTrailCode() throws {
        let wireCode = try #require(Components.Schemas.ErrorCode(rawValue: "device_in_use_by_this_trail"))
        let mapped = GeneratedModelMapper.clientError(.init(
            code: wireCode,
            message: "In use.",
            retryable: false,
            correlationId: "corr",
            details: [],
            causes: []
        ))
        #expect(mapped.code == .deviceInUseByThisTrail)
    }

    @Test("The model name maps; the shown model falls back to the identifier, never the device name")
    func modelNameMaps() throws {
        func device(_ id: String, hardwareModel: String?, modelName: String?) -> Components.Schemas.DeviceDescriptor {
            .init(
                deviceId: "ios-simulator:\(id)",
                reference: "ref\(id)",
                platform: .ios,
                environment: .simulator,
                name: "My test phone",
                runtime: "iOS 27.0",
                hardwareModel: hardwareModel,
                modelName: modelName,
                observedState: .started,
                sessionReadiness: .ready,
                observedMonotonicNanoseconds: 1
            )
        }
        let response = Components.Schemas.DeviceListResponse(
            devices: [
                device("a", hardwareModel: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro", modelName: "iPhone 17 Pro"),
                device("b", hardwareModel: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro", modelName: nil),
                device("c", hardwareModel: nil, modelName: nil),
            ],
            diagnostics: [],
            metadata: Self.metadata
        )

        let list = try GeneratedModelMapper.deviceList(response)

        #expect(list.devices.map(\.modelName) == ["iPhone 17 Pro", nil, nil])
        #expect(list.devices.map(\.shownModel) == [
            "iPhone 17 Pro", "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro", nil,
        ])
    }
}

private actor DeviceForgetAPIStub: APIProtocol {
    private var input: Operations.ForgetDevice.Input?
    private var prepareInput: Operations.PrepareDevice.Input?

    func prepareDevice(
        _ input: Operations.PrepareDevice.Input
    ) async throws -> Operations.PrepareDevice.Output {
        prepareInput = input
        let body: Components.Schemas.DevicePrepareRequest = switch input.body {
        case let .json(body): body
        }
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(
                deviceId: body.deviceId,
                metadata: .init(
                    protocolVersion: .init(
                        major: Int(TrailProtocolVersion.current.major),
                        minor: Int(TrailProtocolVersion.current.minor)
                    ),
                    correlationId: "corr-device-prepare"
                )
            ))
        ))
    }

    func recordedPrepareInput() -> Operations.PrepareDevice.Input? { prepareInput }

    private var deleteInput: Operations.DeleteDevice.Input?

    func deleteDevice(
        _ input: Operations.DeleteDevice.Input
    ) async throws -> Operations.DeleteDevice.Output {
        deleteInput = input
        let body: Components.Schemas.DeviceDeleteRequest = switch input.body {
        case let .json(body): body
        }
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(
                deviceId: body.deviceId,
                metadata: .init(
                    protocolVersion: .init(
                        major: Int(TrailProtocolVersion.current.major),
                        minor: Int(TrailProtocolVersion.current.minor)
                    ),
                    correlationId: "corr-device-delete"
                )
            ))
        ))
    }

    func recordedDeleteInput() -> Operations.DeleteDevice.Input? { deleteInput }

    func restartDevice(
        _ input: Operations.RestartDevice.Input
    ) async throws -> Operations.RestartDevice.Output {
        _ = input
        throw UnexpectedDeviceForgetAPICall()
    }

    func forgetDevice(
        _ input: Operations.ForgetDevice.Input
    ) async throws -> Operations.ForgetDevice.Output {
        self.input = input
        let body: Components.Schemas.DeviceForgetRequest = switch input.body {
        case let .json(body): body
        }
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(
                deviceId: body.deviceId,
                metadata: .init(
                    protocolVersion: .init(
                        major: Int(TrailProtocolVersion.current.major),
                        minor: Int(TrailProtocolVersion.current.minor)
                    ),
                    correlationId: "corr-device-forget"
                )
            ))
        ))
    }

    func recordedInput() -> Operations.ForgetDevice.Input? { input }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedDeviceForgetAPICall()
    }

    func listDevices(_ input: Operations.ListDevices.Input) async throws -> Operations.ListDevices.Output {
        _ = input
        throw UnexpectedDeviceForgetAPICall()
    }

    func listSessions(_ input: Operations.ListSessions.Input) async throws -> Operations.ListSessions.Output {
        _ = input
        throw UnexpectedDeviceForgetAPICall()
    }

    func probeSession(_ input: Operations.ProbeSession.Input) async throws -> Operations.ProbeSession.Output {
        _ = input
        throw UnexpectedDeviceForgetAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedDeviceForgetAPICall()
    }

    func captureScreenImage(
        _ input: Operations.CaptureScreenImage.Input
    ) async throws -> Operations.CaptureScreenImage.Output {
        _ = input
        throw UnexpectedDeviceForgetAPICall()
    }

    func capturePerceptionSnapshot(
        _ input: Operations.CapturePerceptionSnapshot.Input
    ) async throws -> Operations.CapturePerceptionSnapshot.Output {
        _ = input
        throw UnexpectedDeviceForgetAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedDeviceForgetAPICall()
    }

    func waitForSynchronization(
        _ input: Operations.WaitForSynchronization.Input
    ) async throws -> Operations.WaitForSynchronization.Output {
        _ = input
        throw UnexpectedDeviceForgetAPICall()
    }

    func shutdownDaemon(
        _ input: Operations.ShutdownDaemon.Input
    ) async throws -> Operations.ShutdownDaemon.Output {
        _ = input
        throw UnexpectedDeviceForgetAPICall()
    }
}

private struct UnexpectedDeviceForgetAPICall: Error {}
