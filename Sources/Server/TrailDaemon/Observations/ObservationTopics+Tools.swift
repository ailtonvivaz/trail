import Foundation
import TrailRuntime
import TrailTools
import TrailAPITypes

extension ObservationTopicRegistry {
    /// Slow tool states: performance, simulator services, accessibility settings, React Native,
    /// network traffic. Each is the finite read its REST route does, with the same payload object
    /// the route answers. Performance is a sample by nature and stays on its interval; the others
    /// are read again on the change signal of their source and, as a net for a change nothing
    /// signals, every `Self.toolSafetyInterval`.
    ///
    /// Camera health is not here: its read takes the Camera lifecycle slot of the device (a
    /// concurrent mutation answers `claimConflict`), so a poll the person's own changes cannot
    /// see would turn their mutations into conflicts. The `camera` topic is pushed by the Camera
    /// controller itself (`ObservationTopics+Camera.swift`).
    static func toolTopics(application: DaemonApplication) -> [ObservationTopicDescriptor] {
        [
            performance(application: application),
            simulatorServices(application: application),
            accessibilitySettings(application: application),
            reactNative(application: application),
            networkTraffic(application: application),
            biometricEnrollment(application: application),
        ]
    }

    /// `biometricEnrollment`: whether the device has a face or fingerprint enrolled, as
    /// `POST /v0/tools/biometrics/enrollment/get` answers. Read again on Trail's own enrollment
    /// changes, the iOS Simulator's enrollment notification and, on the Android Emulator (enrolled
    /// from Settings), the screen change signal; every `toolSafetyInterval` as a net.
    static func biometricEnrollment(application: DaemonApplication) -> ObservationTopicDescriptor {
        signaledDeviceTopic(
            name: "biometricEnrollment",
            safetyInterval: toolSafetyInterval,
            signals: { deviceID, _ in
                await application.observeBiometricEnrollmentChanges(
                    deviceID: deviceID,
                    owner: try Self.toolObserverOwner(operation: "tools.biometrics.observe-enrollment")
                )
            },
            recoveries: { application.deviceAvailabilityChanges() }
        ) { deviceID, _ -> Components.Schemas.BiometricEnrollmentResponse in
            let result = try await application.getBiometricEnrollment(
                deviceID: deviceID,
                owner: try Self.toolObserverOwner(operation: "tools.biometrics.get-enrollment")
            )
            return try DaemonWireMapper.biometricEnrollment(
                result,
                correlationID: toolPayloadCorrelationID,
                protocolVersion: .current
            )
        }
    }

    /// `performance`: the latest sample of `POST /v0/tools/performance/sample`.
    /// Params: `applicationId?`, `processId?` (positive integer).
    static func performance(application: DaemonApplication) -> ObservationTopicDescriptor {
        requiringValidParameters(polledDeviceTopic(
            name: "performance",
            interval: .milliseconds(1_500)
        ) { deviceID, key -> Components.Schemas.PerformanceSampleResponse in
            let sample = try await application.samplePerformance(
                deviceID: deviceID,
                request: try Self.performanceRequest(in: key),
                owner: Self.toolObserverOwner(operation: "tools.performance.sample")
            )
            return try DaemonWireMapper.performanceSample(
                sample,
                correlationID: toolPayloadCorrelationID,
                protocolVersion: .current
            )
        }) { key in
            _ = try Self.performanceRequest(in: key)
        }
    }

    /// `simulatorServices`: the device's Simulator profile as the profile read answers it. Every
    /// change of the profile goes through the daemon's profile controller, which signals it, and a
    /// guest job the profile keeps off exiting by itself is a process-exit event on its host pid
    /// (the controller re-resolves the pids after each read). The device booting or shutting down
    /// is read on the safety interval.
    /// Params: `bundleId?` (also what that installed app declares).
    static func simulatorServices(application: DaemonApplication) -> ObservationTopicDescriptor {
        signaledDeviceTopic(
            name: "simulatorServices",
            safetyInterval: toolSafetyInterval,
            signals: { deviceID, _ in application.simulatorProfile.changes(for: deviceID) },
            recoveries: { application.deviceAvailabilityChanges() }
        ) { deviceID, key -> Components.Schemas.SimulatorProfileResponse in
            let report = try await application.simulatorProfile.report(
                deviceID: deviceID,
                bundleID: key.parameters["bundleId"]
            )
            return DaemonSimulatorProfileWire.profile(
                report,
                correlationID: toolPayloadCorrelationID,
                protocolVersion: .current
            )
        }
    }

    /// `accessibilitySettings`: the device's accessibility settings. Re-read when the daemon
    /// changes one and, on the iOS Simulator, when its preference files change; on the Android
    /// Emulator, when the Runner pushes a settings change made outside Trail. Safety read
    /// on the interval. Params: `mode?`
    /// (`fast` | `full`, default `full` as the Desktop reads them).
    static func accessibilitySettings(application: DaemonApplication) -> ObservationTopicDescriptor {
        requiringValidParameters(settingsSignaledTopic(
            name: "accessibilitySettings",
            signals: { deviceID, _ in await application.observeAccessibilitySettingChanges(deviceID: deviceID) },
            recoveries: { application.deviceAvailabilityChanges() }
        ) { deviceID, key -> Components.Schemas.AccessibilitySettingsResponse in
            let result = try await application.readAccessibilitySettings(
                deviceID: deviceID,
                mode: try Self.accessibilitySettingsMode(in: key),
                owner: Self.toolObserverOwner(operation: "tools.accessibility.settings.read")
            )
            return try DaemonWireMapper.accessibilitySettings(
                result,
                correlationID: toolPayloadCorrelationID,
                protocolVersion: .current
            )
        }) { key in
            _ = try Self.accessibilitySettingsMode(in: key)
        }
    }

    /// A settings-like topic (`accessibilitySettings`, `screenReader`): signaled like any other,
    /// with the `toolSafetyInterval`/`safetySeconds` net, except on a physical iPhone, which has no
    /// reliable push for the accessibility settings: there the `ios_device_settings` poll exception (10 s) is the
    /// timer, running only while somebody observes (the source lives as long as a subscriber) and logged
    /// by name. `pollsPhysicalDevice: false` (`screenReader`: VoiceOver has its own push there, the
    /// connection's `cache.vot` observation) keeps the plain safety net on a physical iPhone too. The signal side is unchanged: a provider's `AccessibilitySettingsChangeObserving`
    /// stream (task 2.3 feeds it with the Darwin notification) re-reads at once, and so does every
    /// change made through the daemon. Simulator and emulator keep their own cadence.
    static func settingsSignaledTopic<Value: Codable & Hashable & Sendable>(
        name: String,
        safetyInterval: Duration = toolSafetyInterval,
        pollsPhysicalDevice: Bool = true,
        signals: @escaping @Sendable (DeviceID, ObservationKey) async throws -> AsyncStream<Void>,
        recoveries: @escaping @Sendable () -> AsyncStream<Void>,
        read: @escaping @Sendable (DeviceID, ObservationKey) async throws -> Value
    ) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: name,
            topicClass: .state,
            scope: .device,
        ) { key, client in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The \(name) topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            let physical = deviceID.namespace == .iOSDevice && pollsPhysicalDevice
            let exception = ObservationPollExceptions.iOSDeviceSettings
            return try await Self.signaledDeviceTopic(
                name: name,
                safetyInterval: physical ? exception.interval : safetyInterval,
                pollException: physical ? exception : nil,
                signals: signals,
                recoveries: recoveries,
                read: read
            ).makeFeed(key, client)
        }
    }

    /// `reactNative`: the app's React Native inspection status. Re-read when the traffic's
    /// inspector attaches or loses its socket, when an app is displaced or reconnected, and when
    /// the process behind the Metro the last read found exits (Metro stopping is an event). Metro STARTING (and listing another target) has no event: the read on
    /// a timer is the `metro_start` poll exception (`ObservationPollExceptions`). Params:
    /// `applicationId`.
    static func reactNative(application: DaemonApplication) -> ObservationTopicDescriptor {
        requiringValidParameters(signaledDeviceTopic(
            name: "reactNative",
            // Metro starting has no event (measured): a named last-resort poll, as fast as
            // the Desktop's former 5 s. Stopping is an event.
            safetyInterval: ObservationPollExceptions.metroStart.interval,
            pollException: ObservationPollExceptions.metroStart,
            signals: { deviceID, key in
                application.reactNativeChanges(
                    deviceID: deviceID,
                    applicationID: try Self.requiredParameter("applicationId", in: key)
                )
            },
            recoveries: { application.deviceAvailabilityChanges() }
        ) { deviceID, key -> Components.Schemas.ReactNativeStatusResponse in
            let applicationID = try Self.requiredParameter("applicationId", in: key)
            let status = try await application.reactNativeStatus(
                deviceID: deviceID,
                applicationID: applicationID,
                owner: Self.toolObserverOwner(operation: "tools.reactNative.status")
            )
            return DaemonWireMapper.reactNativeStatus(
                status,
                deviceID: deviceID,
                applicationID: applicationID,
                correlationID: toolPayloadCorrelationID,
                protocolVersion: .current
            )
        }) { key in
            _ = try Self.requiredParameter("applicationId", in: key)
        }
    }

    /// `networkTraffic`: the device's Network capture state, read again when it changes
    /// (start, stop, attachment or inspector change). The open connection count moves with every
    /// request and is not signaled: it shows on the safety interval. No params.
    static func networkTraffic(application: DaemonApplication) -> ObservationTopicDescriptor {
        signaledDeviceTopic(
            name: "networkTraffic",
            safetyInterval: toolSafetyInterval,
            signals: { deviceID, _ in application.networkTrafficChanges(deviceID: deviceID) },
            recoveries: { application.deviceAvailabilityChanges() }
        ) { deviceID, _ -> Components.Schemas.NetworkTrafficStateResponse in
            try DaemonWireMapper.networkTrafficState(
                try await application.networkTrafficState(deviceID: deviceID),
                correlationID: toolPayloadCorrelationID,
                protocolVersion: .current
            )
        }
    }

    // MARK: Helpers

    private static let toolPayloadCorrelationID = "observation"

    /// The net read of the signaled tool topics, for what their sources do not signal.
    private static let toolSafetyInterval: Duration = .seconds(30)

    /// The daemon's observer owns every finite lease these reads take (one per read, released by
    /// the read itself): the subscription is never a Session owner, and a client that left holds
    /// nothing.
    private static func toolObserverOwner(operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .daemon,
            clientInstanceID: observerClientInstanceID,
            operation: operation,
            correlationID: "observation-\(operation)"
        )
    }

    /// A malformed parameter refuses the subscription (`observe.unsubscribed` with the error)
    /// instead of becoming an `unavailable` reading that would never change.
    private static func requiringValidParameters(
        _ descriptor: ObservationTopicDescriptor,
        validate: @escaping @Sendable (ObservationKey) throws -> Void
    ) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: descriptor.name,
            topicClass: descriptor.topicClass,
            scope: descriptor.scope,
        ) { key, client in
            try validate(key)
            return try await descriptor.makeFeed(key, client)
        }
    }

    static func requiredParameter(_ name: String, in key: ObservationKey) throws -> String {
        guard let value = key.parameters[name], !value.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "The \(key.topic) topic needs the \(name) parameter.",
                details: [.init(key: "field", value: "params.\(name)")]
            )
        }
        return value
    }

    private static func integerParameter(_ name: String, in key: ObservationKey) throws -> Int? {
        guard let text = key.parameters[name] else { return nil }
        guard let value = Int(text) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The \(name) parameter of the \(key.topic) topic must be an integer.",
                details: [.init(key: "field", value: "params.\(name)")]
            )
        }
        return value
    }

    private static func performanceRequest(in key: ObservationKey) throws -> PerformanceSampleRequest {
        try PerformanceSampleRequest(
            applicationID: key.parameters["applicationId"],
            processID: integerParameter("processId", in: key)
        )
    }

    private static func accessibilitySettingsMode(
        in key: ObservationKey
    ) throws -> TrailTools.AccessibilitySettingsReadMode {
        guard let text = key.parameters["mode"] else { return .full }
        guard let mode = TrailTools.AccessibilitySettingsReadMode(rawValue: text) else {
            throw TrailError(
                code: .invalidArgument,
                message: "Unknown accessibility settings mode.",
                details: [.init(key: "field", value: "params.mode")]
            )
        }
        return mode
    }
}
