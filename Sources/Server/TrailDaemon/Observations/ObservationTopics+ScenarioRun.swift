import Foundation
import TrailRuntime
import TrailWorkspace
import TrailAPITypes

extension ObservationTopicRegistry {
    static let scenarioRunTopicName = "scenarioRun"

    /// `scenarioRun` (device, state): the device's latest Scenario Run, in the shape of the Run
    /// read route (`ScenarioRunResponse`). The Run controller publishes every change the runner
    /// makes (started, each step, the verdict); nothing is read on a timer. No value until the
    /// device's first Run since the daemon started; a finished Run stays until the next one.
    static func scenarioRun(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: scenarioRunTopicName,
            topicClass: .state,
            scope: .device,
        ) { key, _ in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The scenarioRun topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            try Self.refuseParameters(key)
            return StateObservationFeed<Components.Schemas.ScenarioRunResponse> {
                Self.relay(bufferingNewest: true) { continuation in
                    for await run in application.scenarioRunStates.changes(for: deviceID) {
                        try Task.checkCancellation()
                        continuation.yield(try DaemonScenarioWire.runResponse(
                            run,
                            directory: application.scenarioRunStore.directory(for: run.id),
                            correlationID: "observation",
                            protocolVersion: .current
                        ))
                    }
                    try Task.checkCancellation()
                }
            }
        }
    }
}
