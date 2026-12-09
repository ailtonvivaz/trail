import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient Network wire")
struct TrailClientNetworkWireTests {
    @Test("Configure maps current protocol, stable identity, configuration, and result")
    func configureMapsRequestAndResult() async throws {
        let api = NetworkAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)
        let configuration = try NetworkProxyConfiguration(
            host: "10.0.2.2",
            port: 8_888,
            caCertificatePath: "/tmp/trail-ca.pem",
            trafficID: networkTrafficID,
            applicationID: networkApplicationID
        )

        let result = try await wire.configureNetworkProxy(
            deviceID: networkDeviceID,
            configuration: configuration,
            clientKind: .cli,
            clientInstanceID: "cli-network-01"
        )

        let input = try #require(await api.recordedConfigureInput())
        #expect(input.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        let body: Components.Schemas.NetworkProxyConfigurationRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.deviceId == networkDeviceID)
        #expect(body.clientKind == .cli)
        #expect(body.clientInstanceId == "cli-network-01")
        #expect(body.host == "10.0.2.2")
        #expect(body.port == 8_888)
        #expect(body.caCertificatePath == "/tmp/trail-ca.pem")
        #expect(body.trafficId == networkTrafficID)
        #expect(body.applicationId == networkApplicationID)
        #expect(result.deviceID == networkDeviceID)
        #expect(result.proxy == "10.0.2.2:8888")
        #expect(result.mechanism == "trail-hooks")
        #expect(result.caInstalled)
        #expect(result.requiresRelaunch)
        #expect(result.metadata.protocolVersion == .current)
    }

    @Test("Clear and probe preserve their operation-specific identity")
    func clearAndProbeMapIdentity() async throws {
        let api = NetworkAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let clear = try await wire.clearNetworkProxy(
            deviceID: networkDeviceID,
            clientKind: .test,
            clientInstanceID: "test-network-clear"
        )
        let probe = try await wire.probeNetworkProxy(
            deviceID: networkDeviceID,
            trafficID: networkTrafficID,
            applicationID: networkApplicationID,
            clientKind: .test,
            clientInstanceID: "test-network-probe"
        )

        let clearInput = try #require(await api.recordedClearInput())
        #expect(clearInput.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        let clearBody: Components.Schemas.NetworkProxyClearRequest = switch clearInput.body {
        case let .json(body): body
        }
        #expect(clearBody.deviceId == networkDeviceID)
        #expect(clearBody.clientKind == .test)
        #expect(clearBody.clientInstanceId == "test-network-clear")

        let probeInput = try #require(await api.recordedProbeInput())
        #expect(probeInput.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        let probeBody: Components.Schemas.NetworkProxyProbeRequest = switch probeInput.body {
        case let .json(body): body
        }
        #expect(probeBody.deviceId == networkDeviceID)
        #expect(probeBody.clientKind == .test)
        #expect(probeBody.clientInstanceId == "test-network-probe")
        #expect(probeBody.trafficId == networkTrafficID)
        #expect(probeBody.applicationId == networkApplicationID)
        #expect(clear.cleared)
        #expect(probe.verified)
        #expect(probe.trafficID == networkTrafficID)
        #expect(probe.processID == 4_242)
    }

    @Test(
        "Network selectors resolve to the canonical response device",
        arguments: NetworkWireOperation.allCases
    )
    fileprivate func selectorResolvesToCanonicalDevice(operation: NetworkWireOperation) async throws {
        let canonicalDeviceID = "ios-simulator:canonical"
        let api = NetworkAPIStub(
            configureOutput: sampleNetworkConfigureOutput(deviceID: canonicalDeviceID),
            clearOutput: sampleNetworkClearOutput(deviceID: canonicalDeviceID),
            probeOutput: sampleNetworkProbeOutput(deviceID: canonicalDeviceID)
        )
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let resultDeviceID: String = switch operation {
        case .configure:
            try await wire.configureNetworkProxy(
                deviceID: "@started",
                configuration: NetworkProxyConfiguration(
                    port: 8_888,
                    trafficID: networkTrafficID,
                    applicationID: networkApplicationID
                ),
                clientKind: .test,
                clientInstanceID: "test-network-selector"
            ).deviceID
        case .clear:
            try await wire.clearNetworkProxy(
                deviceID: "@started",
                clientKind: .test,
                clientInstanceID: "test-network-selector"
            ).deviceID
        case .probe:
            try await wire.probeNetworkProxy(
                deviceID: "@started",
                trafficID: networkTrafficID,
                applicationID: networkApplicationID,
                clientKind: .test,
                clientInstanceID: "test-network-selector"
            ).deviceID
        }
        #expect(resultDeviceID == canonicalDeviceID)
    }
}

private let networkDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"
private let networkTrafficID = "traffic-01"
private let networkApplicationID = "com.example.Sample"

private enum NetworkWireOperation: CaseIterable, Sendable {
    case configure
    case clear
    case probe
}

private actor NetworkAPIStub: APIProtocol {
    private let configureOutput: Operations.ConfigureNetworkProxy.Output
    private let clearOutput: Operations.ClearNetworkProxy.Output
    private let probeOutput: Operations.ProbeNetworkProxy.Output
    private var configureInput: Operations.ConfigureNetworkProxy.Input?
    private var clearInput: Operations.ClearNetworkProxy.Input?
    private var probeInput: Operations.ProbeNetworkProxy.Input?

    init(
        configureOutput: Operations.ConfigureNetworkProxy.Output = sampleNetworkConfigureOutput(),
        clearOutput: Operations.ClearNetworkProxy.Output = sampleNetworkClearOutput(),
        probeOutput: Operations.ProbeNetworkProxy.Output = sampleNetworkProbeOutput()
    ) {
        self.configureOutput = configureOutput
        self.clearOutput = clearOutput
        self.probeOutput = probeOutput
    }

    func configureNetworkProxy(
        _ input: Operations.ConfigureNetworkProxy.Input
    ) async throws -> Operations.ConfigureNetworkProxy.Output {
        configureInput = input
        return configureOutput
    }

    func clearNetworkProxy(
        _ input: Operations.ClearNetworkProxy.Input
    ) async throws -> Operations.ClearNetworkProxy.Output {
        clearInput = input
        return clearOutput
    }

    func probeNetworkProxy(
        _ input: Operations.ProbeNetworkProxy.Input
    ) async throws -> Operations.ProbeNetworkProxy.Output {
        probeInput = input
        return probeOutput
    }

    func recordedConfigureInput() -> Operations.ConfigureNetworkProxy.Input? { configureInput }
    func recordedClearInput() -> Operations.ClearNetworkProxy.Input? { clearInput }
    func recordedProbeInput() -> Operations.ProbeNetworkProxy.Input? { probeInput }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedNetworkAPICall()
    }

    func listDevices(_ input: Operations.ListDevices.Input) async throws -> Operations.ListDevices.Output {
        _ = input
        throw UnexpectedNetworkAPICall()
    }

    func listSessions(_ input: Operations.ListSessions.Input) async throws -> Operations.ListSessions.Output {
        _ = input
        throw UnexpectedNetworkAPICall()
    }

    func probeSession(_ input: Operations.ProbeSession.Input) async throws -> Operations.ProbeSession.Output {
        _ = input
        throw UnexpectedNetworkAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedNetworkAPICall()
    }

    func captureScreenImage(
        _ input: Operations.CaptureScreenImage.Input
    ) async throws -> Operations.CaptureScreenImage.Output {
        _ = input
        throw UnexpectedNetworkAPICall()
    }

    func capturePerceptionSnapshot(
        _ input: Operations.CapturePerceptionSnapshot.Input
    ) async throws -> Operations.CapturePerceptionSnapshot.Output {
        _ = input
        throw UnexpectedNetworkAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedNetworkAPICall()
    }

    func waitForSynchronization(
        _ input: Operations.WaitForSynchronization.Input
    ) async throws -> Operations.WaitForSynchronization.Output {
        _ = input
        throw UnexpectedNetworkAPICall()
    }

    func shutdownDaemon(
        _ input: Operations.ShutdownDaemon.Input
    ) async throws -> Operations.ShutdownDaemon.Output {
        _ = input
        throw UnexpectedNetworkAPICall()
    }
}

private struct UnexpectedNetworkAPICall: Error {}

private func sampleNetworkConfigureOutput(
    deviceID: String = networkDeviceID,
    headerProtocol: String = TrailProtocolVersion.current.description,
    metadataProtocol: Components.Schemas.ProtocolVersion = currentNetworkWireProtocol
) -> Operations.ConfigureNetworkProxy.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: headerProtocol),
        body: .json(.init(
            deviceId: deviceID,
            sessionId: "session-network",
            generation: 7,
            proxy: "10.0.2.2:8888",
            mechanism: "trail-hooks",
            caInstalled: true,
            requiresRelaunch: true,
            metadata: .init(protocolVersion: metadataProtocol, correlationId: "corr-network-configure")
        ))
    ))
}

private func sampleNetworkClearOutput(
    deviceID: String = networkDeviceID,
    headerProtocol: String = TrailProtocolVersion.current.description,
    metadataProtocol: Components.Schemas.ProtocolVersion = currentNetworkWireProtocol
) -> Operations.ClearNetworkProxy.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: headerProtocol),
        body: .json(.init(
            deviceId: deviceID,
            sessionId: "session-network",
            generation: 8,
            cleared: true,
            metadata: .init(protocolVersion: metadataProtocol, correlationId: "corr-network-clear")
        ))
    ))
}

private func sampleNetworkProbeOutput(
    deviceID: String = networkDeviceID,
    headerProtocol: String = TrailProtocolVersion.current.description,
    metadataProtocol: Components.Schemas.ProtocolVersion = currentNetworkWireProtocol
) -> Operations.ProbeNetworkProxy.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: headerProtocol),
        body: .json(.init(
            deviceId: deviceID,
            sessionId: "session-network",
            generation: 9,
            verified: true,
            trafficId: networkTrafficID,
            processId: 4_242,
            reason: nil,
            metadata: .init(protocolVersion: metadataProtocol, correlationId: "corr-network-probe")
        ))
    ))
}

private let currentNetworkWireProtocol = Components.Schemas.ProtocolVersion(
    major: Int(TrailProtocolVersion.current.major),
    minor: Int(TrailProtocolVersion.current.minor)
)
