import Foundation
import Testing
import TrailCoreAPI

@testable import TrailClient

@Suite("Client adb server restart wire")
struct TrailClientADBServerRestartWireTests {
    @Test("Restarting sends one empty request at the current protocol and completes on 204")
    func restartSucceedsOnNoContent() async throws {
        let api = ADBServerRestartAPIStub()
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .current)

        try await wire.restartADBServer()

        let input = try #require(await api.recordedInput())
        #expect(input.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
    }

    @Test("A daemon that answers another protocol is a protocol mismatch")
    func rejectsOtherResponseProtocol() async {
        let older = TrailProtocolVersion(major: 0, minor: 2)
        #expect(older != .current)
        let api = ADBServerRestartAPIStub(responseProtocol: older.description)
        let wire = CoreOpenAPIWire(api: api, requestedProtocol: .current)

        do {
            try await wire.restartADBServer()
            Issue.record("Expected a protocol mismatch.")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.message == "The daemon selected an incompatible protocol version.")
            #expect(error.details == [
                .init(key: "requested", value: TrailProtocolVersion.current.description),
                .init(key: "received", value: "0.2"),
            ])
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }
}

private actor ADBServerRestartAPIStub: TrailCoreAPI.APIProtocol {
    private var input: Operations.RestartADBServer.Input?
    private let responseProtocol: String

    init(responseProtocol: String = TrailProtocolVersion.current.description) {
        self.responseProtocol = responseProtocol
    }

    func restartADBServer(
        _ input: Operations.RestartADBServer.Input
    ) async throws -> Operations.RestartADBServer.Output {
        self.input = input
        return .noContent(.init(headers: .init(xTrailProtocolVersion: responseProtocol)))
    }

    func recordedInput() -> Operations.RestartADBServer.Input? { input }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedADBServerRestartAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedADBServerRestartAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedADBServerRestartAPICall()
    }

}

private struct UnexpectedADBServerRestartAPICall: Error {}
