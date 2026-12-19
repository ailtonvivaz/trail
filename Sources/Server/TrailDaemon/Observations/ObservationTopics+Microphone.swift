import TrailAPITypes
import TrailLogging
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

    /// `microphoneInputLevel` (global, state): the live level of one of the Mac's inputs. The input is
    /// open only while someone subscribes. Subscribing never asks for access: without it the value says
    /// why, and the daemon tries again when access or the Mac's inputs change.
    static func microphoneInputLevel(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(name: "microphoneInputLevel", topicClass: .state, scope: .global) { key, _ in
            guard key.parameters.keys.allSatisfy({ $0 == "input" }) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The microphoneInputLevel topic takes only an input.",
                    details: [.init(key: "field", value: "input")]
                )
            }
            let input = key.parameters["input"]
            return StateObservationFeed<Components.Schemas.MicrophoneInputLevel> {
                Self.relay(bufferingNewest: true) { continuation in
                    var changes = application.hostMicrophoneChanges().makeAsyncIterator()
                    while !Task.isCancelled {
                        // nil marks a capture that stopped on its own.
                        let (levels, sink) = AsyncStream<Double?>.makeStream(bufferingPolicy: .bufferingNewest(1))
                        let recording: (any HostMicrophoneRecording)?
                        do {
                            recording = try application.monitorHostMicrophone(
                                input, onLevel: { sink.yield($0) }, onFailure: { sink.yield(nil) }
                            )
                        } catch let error as TrailError {
                            TrailLogger(.daemon, "observations").debug(
                                "Mac input not measured", ["error.type": .type(of: error)]
                            )
                            continuation.yield(.init(unavailableReason: Self.inputLevelReason(error)))
                            _ = await changes.next()
                            continue
                        }
                        guard let recording else {
                            continuation.yield(.init(unavailableReason: "unavailable"))
                            return
                        }
                        continuation.yield(.init(level: 0))
                        for await level in levels {
                            guard let level else { break }
                            continuation.yield(.init(level: level))
                        }
                        recording.stop()
                        sink.finish()
                        guard !Task.isCancelled else { return }
                        continuation.yield(.init(unavailableReason: "input_gone"))
                        _ = await changes.next()
                    }
                }
            }
        }
    }

    private static func inputLevelReason(_ error: TrailError) -> String {
        if error.details.contains(where: { $0.key == "reason" && $0.value == "microphone_permission_denied" }) {
            return "microphone_permission_denied"
        }
        return error.code == .targetNotFound ? "input_gone" : "unavailable"
    }

    /// `microphoneDriver` (global, state): Trail Microphone and the open simulators without sound. Read again
    /// after a driver change, a device starting or stopping, or a change of the Mac's audio devices.
    static func microphoneDriver(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(name: "microphoneDriver", topicClass: .state, scope: .global) { key, _ in
            try Self.refuseParameters(key)
            return StateObservationFeed<Components.Schemas.MicrophoneDriverState> {
                SignaledObservationSource(
                    name: "microphoneDriver",
                    safetyInterval: nil,
                    debounce: .milliseconds(300),
                    signals: { application.microphoneDriverChanges() },
                    read: { DaemonWireMapper.microphoneDriver(try await application.microphoneDriverStatus()) }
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
