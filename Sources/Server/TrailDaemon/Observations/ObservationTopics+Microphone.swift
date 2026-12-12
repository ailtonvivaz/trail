import TrailAPITypes
import TrailRuntime
import TrailTools

extension ObservationTopicRegistry {
    static func microphonePresets(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(name: "microphonePresets", topicClass: .state, scope: .global) { key, _ in
            guard key.parameters.count == 1, let applicationID = key.parameters["applicationId"] else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The microphonePresets topic requires an application ID.",
                    details: [.init(key: "field", value: "applicationId")]
                )
            }
            try MicrophoneSelection.validateApplicationID(applicationID)
            return StateObservationFeed<Components.Schemas.MicrophonePresetCollection> {
                SignaledObservationSource(
                    name: "microphonePresets",
                    safetyInterval: nil,
                    debounce: .zero,
                    signals: { application.microphonePresetChanges(applicationID: applicationID) },
                    read: {
                        DaemonWireMapper.microphonePresets(
                            try await application.microphonePresets(applicationID: applicationID)
                        )
                    }
                ).values()
            }
        }
    }

    static func microphone(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(name: "microphone", topicClass: .state, scope: .device) { key, _ in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The microphone topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            try Self.refuseParameters(key)
            return StateObservationFeed<Components.Schemas.MicrophoneState> {
                Self.relay(bufferingNewest: true) { continuation in
                    let states = await application.microphoneController.changes(deviceID: deviceID)
                    for await state in states {
                        try Task.checkCancellation()
                        continuation.yield(DaemonWireMapper.microphone(state))
                    }
                    try Task.checkCancellation()
                }
            }
        }
    }
}
