import Foundation
import TrailRuntime
import TrailTools
import TrailAPITypes

extension ObservationTopicRegistry {
    /// The device's real screen reader on the channel: its state, the element under its
    /// cursor and what it says. One speech follower per registry: the `screenReaderSpeech` topic
    /// and the `screenReaderCursor` signal of a device share one journal reader.
    static func screenReaderTopics(application: DaemonApplication) -> [ObservationTopicDescriptor] {
        let follower = DaemonScreenReaderSpeechFollower(
            signals: { deviceID in
                try await application.screenReaderSpeechSignals(
                    deviceID: deviceID,
                    owner: try Self.screenReaderObserverOwner(operation: "tools.screenReader.speech.observe-changes")
                )
            },
            recoveries: { _ in application.deviceAvailabilityChanges() }
        ) { deviceID, mark in
            let result = try await application.screenReaderRead(
                deviceID: deviceID,
                read: "speech",
                since: mark,
                owner: try Self.screenReaderObserverOwner(operation: "tools.screenReader.speech.read")
            )
            guard case let .speech(speech) = result else {
                throw TrailError(code: .internal, message: "A speech read answered another read.")
            }
            return speech
        }
        return [
            screenReader(application: application),
            screenReaderCursor(application: application, follower: follower),
            screenReaderSpeech(follower: follower),
        ]
    }

    /// `screenReader` (device, state): on or off and which reader, as `POST /v0/screen-reader-states`
    /// reads it. Re-read after every switch made through the daemon (any client) and, on the iOS
    /// Simulator, when its accessibility preferences change (VoiceOver turned on in Settings or
    /// by the Accessibility Shortcut); on the Android Emulator, when the Runner pushes a
    /// settings change (TalkBack turned on in Settings, `enabled_accessibility_services`). 30 s
    /// safety read on both (the net while the Runner is down). A physical iPhone is pushed too: the
    /// device posts `cache.vot` once per VoiceOver toggle, the connection reads the state again and signals
    /// (`IOSDeviceVoiceOverObservation`, merged into `SystemSettingsChangeObserving`); no timer, the same
    /// 30 s safety read.
    static func screenReader(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "screenReader",
            topicClass: .state,
            scope: .device,
        ) { key, client in
            try Self.refuseParameters(key)
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The screenReader topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            return try await Self.settingsSignaledTopic(
                name: "screenReader",
                safetyInterval: .seconds(30),
                pollsPhysicalDevice: false,
                signals: { deviceID, _ in await application.observeScreenReaderStateChanges(deviceID: deviceID) },
                recoveries: { application.deviceAvailabilityChanges() }
            ) { deviceID, _ -> Components.Schemas.ScreenReaderStateResponse in
                let result = try await application.screenReaderState(
                    deviceID: deviceID,
                    enabled: nil,
                    owner: try Self.screenReaderObserverOwner(operation: "tools.screenReader.state")
                )
                return try DaemonWireMapper.screenReaderStateResponse(
                    result,
                    correlationID: "observation",
                    protocolVersion: .current
                )
            }.makeFeed(key, client)
        }
    }

    /// `screenReaderCursor` (device, state): the element under the reader's cursor, as
    /// `POST /v0/screen-reader-reads` with `read: cursor` answers it (unavailable while the reader
    /// is off). Re-read after every command or cursor move made through the daemon and whenever the
    /// reader speaks (a touch on the device or the mirror moves the cursor without a command), plus
    /// a 30 s safety read.
    static func screenReaderCursor(
        application: DaemonApplication,
        follower: DaemonScreenReaderSpeechFollower
    ) -> ObservationTopicDescriptor {
        let descriptor = signaledDeviceTopic(
            name: "screenReaderCursor",
            safetyInterval: .seconds(30),
            signals: { deviceID, _ in
                let speech = await follower.utterances(deviceID: deviceID)
                return ChangeSignals.merged([
                    application.screenReaderChanges(deviceID: deviceID),
                    Self.voidSignal(speech),
                ])
            },
            recoveries: { application.deviceAvailabilityChanges() }
        ) { deviceID, _ -> Components.Schemas.ScreenReaderReadResponse in
            let result = try await application.screenReaderRead(
                deviceID: deviceID,
                read: "cursor",
                since: nil,
                owner: try Self.screenReaderObserverOwner(operation: "tools.screenReader.cursor.read")
            )
            return try DaemonWireMapper.screenReaderReadResponse(
                result,
                correlationID: "observation",
                protocolVersion: .current
            )
        }
        return ObservationTopicDescriptor(
            name: descriptor.name,
            topicClass: descriptor.topicClass,
            scope: descriptor.scope,
            makeFeed: { key, client in
                try Self.refuseParameters(key)
                return try await descriptor.makeFeed(key, client)
            }
        )
    }

    /// `screenReaderSpeech` (device, flow): every phrase the reader says from the subscription on,
    /// one event per phrase in mark order (`openapi.yaml` `ScreenReaderUtterance`, its `mark` the
    /// same as `read: speech` gives). A command's receipt carries its phrases too; they also come
    /// here, so a client keeps the highest mark it has and skips the ones it already showed.
    static func screenReaderSpeech(follower: DaemonScreenReaderSpeechFollower) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "screenReaderSpeech",
            topicClass: .flow,
            scope: .device,
        ) { key, _ in
            try Self.refuseParameters(key)
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The screenReaderSpeech topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            return FlowObservationFeed<Components.Schemas.ScreenReaderUtterance>.stream {
                let batches = await follower.utterances(deviceID: deviceID)
                let (events, continuation) = AsyncStream<Components.Schemas.ScreenReaderUtterance>.makeStream()
                let relay = Task {
                    for await batch in batches {
                        for utterance in batch { continuation.yield(DaemonWireMapper.screenReaderUtterance(utterance)) }
                    }
                    continuation.finish()
                }
                continuation.onTermination = { @Sendable _ in relay.cancel() }
                return events
            }
        }
    }

    private static func voidSignal<Element: Sendable>(_ stream: AsyncStream<Element>) -> AsyncStream<Void> {
        let (signal, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let relay = Task {
            for await _ in stream { continuation.yield() }
            continuation.finish()
        }
        continuation.onTermination = { @Sendable _ in relay.cancel() }
        return signal
    }

    private static func screenReaderObserverOwner(operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .unknown,
            clientInstanceID: observerClientInstanceID,
            operation: operation,
            correlationID: "observation-\(operation)"
        )
    }
}
