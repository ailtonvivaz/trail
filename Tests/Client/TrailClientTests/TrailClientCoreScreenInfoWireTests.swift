import Testing
import TrailCoreAPI
@testable import TrailClient

/// ScreenInfo of the core slice, through `CoreOpenAPIWire` over a stub of the core client.
@Suite("TrailClient screen info wire (core)")
struct TrailClientCoreScreenInfoWireTests {
    @Test("screenInfo sends the client identity and maps generation and geometry")
    func screenInfoMaps() async throws {
        let api = ScreenInfoCoreAPIStub()
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: TrailProtocolVersion(major: 0, minor: 1))

        let screen = try await wire.screenInfo(deviceID: deviceID, clientKind: .cli, clientInstanceID: "cli-01")

        #expect(screen.generation == 7)
        #expect(screen.geometry.orientation == .portrait)
        let input = try #require(await api.recordedInput())
        #expect(input.headers.xTrailProtocolVersion == "0.1")
        switch input.body {
        case let .json(body):
            #expect(body.deviceId == deviceID)
            #expect(body.clientKind == .cli)
            #expect(body.clientInstanceId == "cli-01")
        }
    }
}

private let deviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"

private actor ScreenInfoCoreAPIStub: TrailCoreAPI.APIProtocol {
    private var input: Operations.GetScreenInfo.Input?

    func recordedInput() -> Operations.GetScreenInfo.Input? { input }

    func getScreenInfo(
        _ input: Operations.GetScreenInfo.Input
    ) async throws -> Operations.GetScreenInfo.Output {
        self.input = input
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: "0.1"),
            body: .json(.init(
                deviceId: deviceID,
                geometry: .init(
                    viewportInScreenPoints: .init(x: 0, y: 0, width: 390, height: 844),
                    pixelSize: .init(width: 1170, height: 2532),
                    scale: 3,
                    orientation: .portrait,
                    devicePhysicalOrientation: nil
                ),
                sessionId: "session-output",
                generation: 7,
                capturedAtMonotonicNanoseconds: 42,
                metadata: .init(protocolVersion: .init(major: 0, minor: 1), correlationId: "corr-output")
            ))
        ))
    }
}
