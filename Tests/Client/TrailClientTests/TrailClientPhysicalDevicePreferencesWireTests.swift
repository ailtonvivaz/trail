import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient physical device preferences wire")
struct TrailClientPhysicalDevicePreferencesWireTests {
    @Test("Physical device preferences read and change round-trip the setting")
    func preferencesRoundTrip() async throws {
        let api = PhysicalPreferencesAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let initial = try await wire.physicalDevicePreferences()
        #expect(!initial.turnOnWirelessWhenPlugged)

        let changed = try await wire.setPhysicalDevicePreferences(
            PhysicalDevicePreferences(turnOnWirelessWhenPlugged: true)
        )
        #expect(changed.turnOnWirelessWhenPlugged)
        let input = try #require(await api.recordedSetPreferencesInput())
        let body: Components.Schemas.PhysicalDevicePreferencesChangeRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.turnOnWirelessWhenPlugged)
        #expect(try await wire.physicalDevicePreferences().turnOnWirelessWhenPlugged)
    }
}

private actor PhysicalPreferencesAPIStub: APIProtocol {
    private var setPreferencesInput: Operations.SetPhysicalDevicePreferences.Input?
    private var wirelessWhenPlugged = false

    private static var metadata: Components.Schemas.ResponseMetadata {
        .init(
            protocolVersion: .init(
                major: Int(TrailProtocolVersion.current.major),
                minor: Int(TrailProtocolVersion.current.minor)
            ),
            correlationId: "corr-device-use"
        )
    }

    func recordedSetPreferencesInput() -> Operations.SetPhysicalDevicePreferences.Input? { setPreferencesInput }

    func restartDevice(
        _ input: Operations.RestartDevice.Input
    ) async throws -> Operations.RestartDevice.Output {
        _ = input
        throw UnexpectedPhysicalPreferencesAPICall()
    }

    func listDevices(
        _ input: Operations.ListDevices.Input
    ) async throws -> Operations.ListDevices.Output {
        _ = input
        throw UnexpectedPhysicalPreferencesAPICall()
    }

    func listSessions(
        _ input: Operations.ListSessions.Input
    ) async throws -> Operations.ListSessions.Output {
        _ = input
        throw UnexpectedPhysicalPreferencesAPICall()
    }

    func probeSession(
        _ input: Operations.ProbeSession.Input
    ) async throws -> Operations.ProbeSession.Output {
        _ = input
        throw UnexpectedPhysicalPreferencesAPICall()
    }

    func getScreenInfo(
        _ input: Operations.GetScreenInfo.Input
    ) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedPhysicalPreferencesAPICall()
    }

    func captureScreenImage(
        _ input: Operations.CaptureScreenImage.Input
    ) async throws -> Operations.CaptureScreenImage.Output {
        _ = input
        throw UnexpectedPhysicalPreferencesAPICall()
    }

    func capturePerceptionSnapshot(
        _ input: Operations.CapturePerceptionSnapshot.Input
    ) async throws -> Operations.CapturePerceptionSnapshot.Output {
        _ = input
        throw UnexpectedPhysicalPreferencesAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedPhysicalPreferencesAPICall()
    }

    func waitForSynchronization(
        _ input: Operations.WaitForSynchronization.Input
    ) async throws -> Operations.WaitForSynchronization.Output {
        _ = input
        throw UnexpectedPhysicalPreferencesAPICall()
    }

    func shutdownDaemon(
        _ input: Operations.ShutdownDaemon.Input
    ) async throws -> Operations.ShutdownDaemon.Output {
        _ = input
        throw UnexpectedPhysicalPreferencesAPICall()
    }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedPhysicalPreferencesAPICall()
    }

    func getPhysicalDevicePreferences(
        _ input: Operations.GetPhysicalDevicePreferences.Input
    ) async throws -> Operations.GetPhysicalDevicePreferences.Output {
        _ = input
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(turnOnWirelessWhenPlugged: wirelessWhenPlugged, metadata: Self.metadata))
        ))
    }

    func setPhysicalDevicePreferences(
        _ input: Operations.SetPhysicalDevicePreferences.Input
    ) async throws -> Operations.SetPhysicalDevicePreferences.Output {
        setPreferencesInput = input
        let body: Components.Schemas.PhysicalDevicePreferencesChangeRequest = switch input.body {
        case let .json(body): body
        }
        wirelessWhenPlugged = body.turnOnWirelessWhenPlugged
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(.init(turnOnWirelessWhenPlugged: wirelessWhenPlugged, metadata: Self.metadata))
        ))
    }
}

private struct UnexpectedPhysicalPreferencesAPICall: Error {}
