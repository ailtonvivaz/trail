import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient Network traffic wire")
struct TrailClientNetworkTrafficWireTests {
    @Test("An automatic start asks for JavaScript only")
    func automaticStart() async throws {
        let api = NetworkTrafficAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)
        _ = try await wire.startNetworkTraffic(
            deviceID: trafficDeviceID,
            applicationID: trafficApplicationID,
            trafficID: trafficID,
            javascriptOnly: true,
            clientKind: .desktop,
            clientInstanceID: "desktop-network-traffic"
        )
        let input = try #require(await api.startInput())
        switch input.body {
        case let .json(body): #expect(body.javascriptOnly == true)
        }
    }

    @Test("start, state, and stop preserve operation identity and the current protocol")
    func lifecycleRoundTrip() async throws {
        let api = NetworkTrafficAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let started = try await wire.startNetworkTraffic(
            deviceID: trafficDeviceID,
            applicationID: trafficApplicationID,
            trafficID: trafficID,
            javascriptOnly: true,
            clientKind: .cli,
            clientInstanceID: "cli-network-traffic"
        )
        let status = try await wire.networkTrafficState(
            deviceID: trafficDeviceID,
            clientKind: .desktop,
            clientInstanceID: "desktop-network-traffic"
        )
        let stopped = try await wire.stopNetworkTraffic(
            deviceID: trafficDeviceID,
            clientKind: .test,
            clientInstanceID: "test-network-traffic"
        )

        let startInput = try #require(await api.startInput())
        #expect(startInput.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        let startBody: Components.Schemas.NetworkTrafficStartRequest = switch startInput.body {
        case let .json(body): body
        }
        #expect(startBody.deviceId == trafficDeviceID)
        #expect(startBody.applicationId == trafficApplicationID)
        #expect(startBody.trafficId == trafficID)
        #expect(startBody.javascriptOnly == true)
        #expect(startBody.clientKind == .cli)
        #expect(startBody.clientInstanceId == "cli-network-traffic")

        let stateInput = try #require(await api.stateInput())
        let stateBody: Components.Schemas.NetworkTrafficDeviceRequest = switch stateInput.body {
        case let .json(body): body
        }
        #expect(stateBody.deviceId == trafficDeviceID)
        #expect(stateBody.clientKind == .desktop)
        #expect(stateBody.clientInstanceId == "desktop-network-traffic")

        let stopInput = try #require(await api.stopInput())
        let stopBody: Components.Schemas.NetworkTrafficDeviceRequest = switch stopInput.body {
        case let .json(body): body
        }
        #expect(stopBody.deviceId == trafficDeviceID)
        #expect(stopBody.clientKind == .test)
        #expect(stopBody.clientInstanceId == "test-network-traffic")

        #expect(started.lifecycle == .reattachRequired)
        #expect(started.trafficID == trafficID)
        #expect(started.applicationID == trafficApplicationID)
        #expect(started.generation == 3)
        #expect(status.lifecycle == .intercepting)
        #expect(status.verified == true)
        #expect(status.openConnectionCount == 2)
        #expect(stopped.lifecycle == .off)
        #expect(stopped.metadata.protocolVersion == .current)
    }

    @Test("A manual start accepts debug traffic and omits the JavaScript restriction")
    func manualDebugInspection() async throws {
        let api = NetworkTrafficAPIStub(
            startOutput: networkTrafficStartOutput(lifecycle: .intercepting, source: .debug)
        )
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let started = try await wire.startNetworkTraffic(
            deviceID: trafficDeviceID,
            applicationID: trafficApplicationID,
            trafficID: trafficID,
            javascriptOnly: false,
            clientKind: .desktop,
            clientInstanceID: "desktop-network-traffic"
        )

        #expect(started.source == .debug)
        let input = try #require(await api.startInput())
        guard case let .json(body) = input.body else { return }
        #expect(body.javascriptOnly == nil)
    }

    @Test("traffic selector resolves to the canonical response device")
    func selectorResolvesToCanonicalDevice() async throws {
        let canonicalDeviceID = "ios-simulator:canonical"
        let api = NetworkTrafficAPIStub(
            stateOutput: networkTrafficStateOutput(
                lifecycle: .intercepting,
                deviceID: canonicalDeviceID
            )
        )
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let result = try await wire.networkTrafficState(
            deviceID: "@started",
            clientKind: .test,
            clientInstanceID: "traffic-selector"
        )

        #expect(result.deviceID == canonicalDeviceID)
        let input = try #require(await api.stateInput())
        guard case let .json(body) = input.body else { return }
        #expect(body.deviceId == "@started")
    }
}

private let trafficDeviceID = "ios-simulator:traffic-device"
private let trafficApplicationID = "com.example.Sample"
private let trafficID = "traffic-lifecycle-01"

private actor NetworkTrafficAPIStub: APIProtocol {
    private let startOutput: Operations.StartNetworkTraffic.Output
    private let stateOutput: Operations.GetNetworkTrafficState.Output
    private let stopOutput: Operations.StopNetworkTraffic.Output
    private var recordedStart: Operations.StartNetworkTraffic.Input?
    private var recordedState: Operations.GetNetworkTrafficState.Input?
    private var recordedStop: Operations.StopNetworkTraffic.Input?

    init(
        startOutput: Operations.StartNetworkTraffic.Output = networkTrafficStartOutput(
            lifecycle: .reattachRequired,
            verified: false,
            reason: "network-app-relaunch-required"
        ),
        stateOutput: Operations.GetNetworkTrafficState.Output = networkTrafficStateOutput(
            lifecycle: .intercepting,
            verified: true,
            openConnectionCount: 2
        ),
        stopOutput: Operations.StopNetworkTraffic.Output = networkTrafficStopOutput(
            lifecycle: .off,
            includeIdentity: false
        )
    ) {
        self.startOutput = startOutput
        self.stateOutput = stateOutput
        self.stopOutput = stopOutput
    }

    func startNetworkTraffic(
        _ input: Operations.StartNetworkTraffic.Input
    ) async throws -> Operations.StartNetworkTraffic.Output {
        recordedStart = input
        return startOutput
    }

    func getNetworkTrafficState(
        _ input: Operations.GetNetworkTrafficState.Input
    ) async throws -> Operations.GetNetworkTrafficState.Output {
        recordedState = input
        return stateOutput
    }

    func stopNetworkTraffic(
        _ input: Operations.StopNetworkTraffic.Input
    ) async throws -> Operations.StopNetworkTraffic.Output {
        recordedStop = input
        return stopOutput
    }

    func startInput() -> Operations.StartNetworkTraffic.Input? { recordedStart }
    func stateInput() -> Operations.GetNetworkTrafficState.Input? { recordedState }
    func stopInput() -> Operations.StopNetworkTraffic.Input? { recordedStop }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedNetworkTrafficAPICall()
    }

    func listDevices(_ input: Operations.ListDevices.Input) async throws -> Operations.ListDevices.Output {
        _ = input
        throw UnexpectedNetworkTrafficAPICall()
    }

    func listSessions(_ input: Operations.ListSessions.Input) async throws -> Operations.ListSessions.Output {
        _ = input
        throw UnexpectedNetworkTrafficAPICall()
    }

    func probeSession(_ input: Operations.ProbeSession.Input) async throws -> Operations.ProbeSession.Output {
        _ = input
        throw UnexpectedNetworkTrafficAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedNetworkTrafficAPICall()
    }

    func captureScreenImage(
        _ input: Operations.CaptureScreenImage.Input
    ) async throws -> Operations.CaptureScreenImage.Output {
        _ = input
        throw UnexpectedNetworkTrafficAPICall()
    }

    func capturePerceptionSnapshot(
        _ input: Operations.CapturePerceptionSnapshot.Input
    ) async throws -> Operations.CapturePerceptionSnapshot.Output {
        _ = input
        throw UnexpectedNetworkTrafficAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedNetworkTrafficAPICall()
    }

    func waitForSynchronization(
        _ input: Operations.WaitForSynchronization.Input
    ) async throws -> Operations.WaitForSynchronization.Output {
        _ = input
        throw UnexpectedNetworkTrafficAPICall()
    }

    func shutdownDaemon(
        _ input: Operations.ShutdownDaemon.Input
    ) async throws -> Operations.ShutdownDaemon.Output {
        _ = input
        throw UnexpectedNetworkTrafficAPICall()
    }
}

private struct UnexpectedNetworkTrafficAPICall: Error {}

private func networkTrafficStartOutput(
    lifecycle: Components.Schemas.NetworkTrafficStateResponse.LifecyclePayload,
    deviceID: String = trafficDeviceID,
    verified: Bool? = nil,
    openConnectionCount: Int = 0,
    reason: String? = nil,
    includeIdentity: Bool = true,
    source: Components.Schemas.NetworkTrafficSource? = nil
) -> Operations.StartNetworkTraffic.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
        body: .json(networkTrafficResponse(
            lifecycle: lifecycle,
            deviceID: deviceID,
            verified: verified,
            openConnectionCount: openConnectionCount,
            reason: reason,
            includeIdentity: includeIdentity,
            source: source
        ))
    ))
}

private func networkTrafficStateOutput(
    lifecycle: Components.Schemas.NetworkTrafficStateResponse.LifecyclePayload,
    deviceID: String = trafficDeviceID,
    verified: Bool? = nil,
    openConnectionCount: Int = 0,
    reason: String? = nil,
    includeIdentity: Bool = true
) -> Operations.GetNetworkTrafficState.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
        body: .json(networkTrafficResponse(
            lifecycle: lifecycle,
            deviceID: deviceID,
            verified: verified,
            openConnectionCount: openConnectionCount,
            reason: reason,
            includeIdentity: includeIdentity
        ))
    ))
}

private func networkTrafficStopOutput(
    lifecycle: Components.Schemas.NetworkTrafficStateResponse.LifecyclePayload,
    deviceID: String = trafficDeviceID,
    verified: Bool? = nil,
    openConnectionCount: Int = 0,
    reason: String? = nil,
    includeIdentity: Bool = true
) -> Operations.StopNetworkTraffic.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
        body: .json(networkTrafficResponse(
            lifecycle: lifecycle,
            deviceID: deviceID,
            verified: verified,
            openConnectionCount: openConnectionCount,
            reason: reason,
            includeIdentity: includeIdentity
        ))
    ))
}

private func networkTrafficResponse(
    lifecycle: Components.Schemas.NetworkTrafficStateResponse.LifecyclePayload,
    deviceID: String,
    verified: Bool?,
    openConnectionCount: Int,
    reason: String?,
    includeIdentity: Bool,
    source: Components.Schemas.NetworkTrafficSource? = nil
) -> Components.Schemas.NetworkTrafficStateResponse {
    .init(
        deviceId: deviceID,
        lifecycle: lifecycle,
        trafficId: includeIdentity ? trafficID : nil,
        applicationId: includeIdentity ? trafficApplicationID : nil,
        sessionId: includeIdentity ? "session-network-traffic" : nil,
        generation: includeIdentity ? 3 : nil,
        proxy: includeIdentity ? "127.0.0.1:19421" : nil,
        mechanism: includeIdentity ? "trail-hooks" : nil,
        caInstalled: includeIdentity ? true : nil,
        requiresRelaunch: includeIdentity ? true : nil,
        verified: verified,
        openConnectionCount: openConnectionCount,
        reason: reason,
        source: source,
        metadata: .init(
            protocolVersion: currentNetworkTrafficWireProtocol,
            correlationId: "corr-network-traffic"
        )
    )
}

private let currentNetworkTrafficWireProtocol = Components.Schemas.ProtocolVersion(
    major: Int(TrailProtocolVersion.current.major),
    minor: Int(TrailProtocolVersion.current.minor)
)
