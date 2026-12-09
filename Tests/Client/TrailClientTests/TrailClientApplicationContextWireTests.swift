import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient Application Context wire")
struct TrailClientApplicationContextWireTests {
    @Test("A device selector resolves to the canonical Application Context identity")
    func selectorResolvesToCanonicalDevice() async throws {
        let api = ApplicationContextAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let result = try await wire.applicationContext(
            deviceID: "7639d677",
            clientKind: .cli,
            clientInstanceID: "cli-application-context-selector"
        )

        #expect(result.deviceID == applicationContextDeviceID)
        #expect(result.visibleApplicationIDs == ["com.example.Left", "com.example.Right"])
        #expect(result.applicationPresence?.presence == .visible)
        let input = try #require(await api.recordedInput())
        guard case let .json(body) = input.body else { return }
        #expect(body.deviceId == "7639d677")
    }
}

private let applicationContextDeviceID = "ios-simulator:7639d677-0000-4000-8000-000000000001"

private let applicationContextSnapshot = ApplicationContextSnapshot(
    deviceID: applicationContextDeviceID,
    sessionID: "session-application-context",
    sessionGeneration: 3,
    surface: .application,
    surfaceApplicationID: "com.example.Left",
    visibleApplicationIDs: ["com.example.Left", "com.example.Right"],
    selectedApplicationID: "com.example.Right",
    applicationPresence: ApplicationPresenceSnapshot(
        targetApplicationID: "com.example.Right",
        targetApplicationInstanceID: nil,
        presence: .visible,
        observedSurface: .application,
        observedApplicationID: "com.example.Left",
        origin: .observed,
        hint: nil,
        revision: ApplicationContextRevision(generation: 3, sequence: 7),
        observedAtMonotonicNanoseconds: 42,
        relaunched: false
    ),
    observationGeneration: 3,
    observationSequence: 7,
    observedAtMonotonicNanoseconds: 42,
    health: .healthy,
    lastFailureCode: nil,
    metrics: ApplicationContextMetrics(
        eventCount: 1,
        pullCount: 2,
        recoveryCount: 0,
        ignoredObservationCount: 0
    ),
    metadata: ResponseMetadata(
        protocolVersion: .current,
        correlationID: "corr-application-context"
    )
)

private actor ApplicationContextAPIStub: APIProtocol {
    private var input: Operations.GetApplicationContext.Input?

    func getApplicationContext(
        _ input: Operations.GetApplicationContext.Input
    ) async throws -> Operations.GetApplicationContext.Output {
        self.input = input
        let body = try JSONDecoder().decode(
            Components.Schemas.ApplicationContextResponse.self,
            from: JSONEncoder().encode(applicationContextSnapshot)
        )
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(body)
        ))
    }

    func recordedInput() -> Operations.GetApplicationContext.Input? { input }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedApplicationContextAPICall()
    }

    func listDevices(_ input: Operations.ListDevices.Input) async throws -> Operations.ListDevices.Output {
        _ = input
        throw UnexpectedApplicationContextAPICall()
    }

    func listSessions(_ input: Operations.ListSessions.Input) async throws -> Operations.ListSessions.Output {
        _ = input
        throw UnexpectedApplicationContextAPICall()
    }

    func probeSession(_ input: Operations.ProbeSession.Input) async throws -> Operations.ProbeSession.Output {
        _ = input
        throw UnexpectedApplicationContextAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedApplicationContextAPICall()
    }

    func captureScreenImage(
        _ input: Operations.CaptureScreenImage.Input
    ) async throws -> Operations.CaptureScreenImage.Output {
        _ = input
        throw UnexpectedApplicationContextAPICall()
    }

    func capturePerceptionSnapshot(
        _ input: Operations.CapturePerceptionSnapshot.Input
    ) async throws -> Operations.CapturePerceptionSnapshot.Output {
        _ = input
        throw UnexpectedApplicationContextAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedApplicationContextAPICall()
    }

    func waitForSynchronization(
        _ input: Operations.WaitForSynchronization.Input
    ) async throws -> Operations.WaitForSynchronization.Output {
        _ = input
        throw UnexpectedApplicationContextAPICall()
    }

    func shutdownDaemon(
        _ input: Operations.ShutdownDaemon.Input
    ) async throws -> Operations.ShutdownDaemon.Output {
        _ = input
        throw UnexpectedApplicationContextAPICall()
    }
}

private struct UnexpectedApplicationContextAPICall: Error {}
