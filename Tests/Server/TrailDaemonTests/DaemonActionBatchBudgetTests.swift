import Foundation
import Testing
@testable import TrailDaemon
import TrailAPITypes
import TrailRuntime

@Suite("Batch time budget")
struct DaemonActionBatchBudgetTests {
    /// A device that never answers a wait, until the wait is cancelled.
    struct StuckPerformer: ActionStepPerformer {
        func performInput(_ request: InputActionRequest) async throws -> ActionReceipt { throw CancellationError() }
        func waitForSynchronization(_ request: SynchronizationWaitRequest) async throws -> SynchronizationResult {
            try await Task.sleep(for: .seconds(3_600))
            throw CancellationError()
        }
        func scroll(_ request: ScrollRequest) async throws -> ScrollResult { throw CancellationError() }
        func performApplicationOperation(_ operation: ActionPlanApplicationOperation) async throws -> ApplicationOperationReceipt {
            throw CancellationError()
        }
    }

    @Test("A batch past its budget fails at the step it was on, with a timeout", .timeLimit(.minutes(1)))
    func overBudget() async throws {
        let step = try JSONDecoder().decode(
            Components.Schemas.ActionBatchStep.self,
            from: Data(#"{"wait_for_settled": {"applicationId": "app.trail.batch", "timeoutMilliseconds": 60000}}"#.utf8)
        )
        let validated = try DaemonActionBatchWire.validate(.init(
            deviceId: "ios-simulator:budget",
            clientKind: .test,
            clientInstanceId: "budget-tests",
            batchId: "00000000-0000-4000-8000-000000000001",
            steps: [step, step]
        ))
        let controller = DaemonActionBatchController(budget: .milliseconds(50))

        let result = try await controller.run(
            batchID: "00000000-0000-4000-8000-000000000001",
            deviceID: try #require(DeviceID(rawValue: "ios-simulator:budget")),
            validated: validated,
            performer: StuckPerformer()
        )

        #expect(result.verdict == .failed)
        #expect(result.steps.map(\.verdict) == [.failed, .skipped])
        #expect(result.steps.first?.code == TrailErrorCode.timeout.rawValue)
        #expect(result.steps.first?.message == "The batch ran longer than 0.05 s, so it stopped here; split it into shorter batches.")
    }
}
