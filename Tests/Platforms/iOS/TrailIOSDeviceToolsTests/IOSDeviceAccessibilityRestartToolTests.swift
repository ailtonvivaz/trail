import Foundation
import Synchronization
import Testing
import TrailIOSDevice
import TrailRuntime
import TrailTools
@testable import TrailIOSDeviceTools

private final class FakeRestartingConnection: IOSDeviceAccessibilityServiceRestarting, Sendable {
    private let outcome: Result<IOSDeviceAccessibilityRestartResult, TrailError>
    private let count = Mutex(0)

    init(_ outcome: Result<IOSDeviceAccessibilityRestartResult, TrailError>) {
        self.outcome = outcome
    }

    var restarts: Int { count.withLock { $0 } }

    func restartAccessibilityService() async throws -> IOSDeviceAccessibilityRestartResult {
        count.withLock { $0 += 1 }
        return try outcome.get()
    }
}

@Suite("Physical iOS device accessibility service restart (D-AX-4)", .timeLimit(.minutes(1)))
struct IOSDeviceAccessibilityRestartToolTests {
    @Test("the connection's result becomes the payload, once")
    func mapsTheResult() async throws {
        let connection = FakeRestartingConnection(.success(.init(recovered: true, elapsedMilliseconds: 1_800)))
        let payload = try await IOSDeviceToolsProvider.restartAccessibilityService(connection: connection)
        #expect(payload == AccessibilityServiceRestartPayload(recovered: true, elapsedMilliseconds: 1_800))
        #expect(connection.restarts == 1)
    }

    @Test("a service that did not come back is reported, not thrown")
    func notRecovered() async throws {
        let connection = FakeRestartingConnection(.success(.init(recovered: false, elapsedMilliseconds: 5_000)))
        let payload = try await IOSDeviceToolsProvider.restartAccessibilityService(connection: connection)
        #expect(payload.recovered == false)
        #expect(payload.elapsedMilliseconds == 5_000)
    }

    @Test("a refused confirmation reaches the caller as confirmation_required")
    func refusalPassesThrough() async {
        let refusal = TrailError.confirmationRequired(ConfirmationRequest(
            effect: .accessibilityServiceRestart,
            summary: "Kills the iPhone's accessibility daemon."
        ))
        let connection = FakeRestartingConnection(.failure(refusal))
        do {
            _ = try await IOSDeviceToolsProvider.restartAccessibilityService(connection: connection)
            Issue.record("Expected confirmation_required")
        } catch let error as TrailError {
            #expect(error.code == .confirmationRequired)
        } catch {
            Issue.record("Unexpected error \(error)")
        }
    }

    @Test("the accessibility capability lists restartService beside the settings operations")
    func capabilityListsRestartService() throws {
        let report = IOSDeviceStateCapabilities.report(offeredServices: [IOSDeviceServiceName.configuration])
        let accessibility = try #require(report.first { $0.id == .accessibility })
        #expect(accessibility.operations.map(\.id).contains("restartService"))
    }
}
