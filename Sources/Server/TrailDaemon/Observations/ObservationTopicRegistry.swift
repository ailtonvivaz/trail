import Foundation
import TrailLogging
import TrailRuntime
import TrailAPITypes

/// One topic the observation channel (`/v0/observations`) can serve.
struct ObservationTopicDescriptor: Sendable {
    enum Scope: String, Sendable { case global, device }

    let name: String
    let topicClass: ObservationTopicClass
    let scope: Scope
    /// Builds the feed for one key. `owner` identifies the client connection for topics that read
    /// through a Session.
    let makeFeed: @Sendable (ObservationKey, ObservationClientIdentity) async throws -> any ObservationFeed
}

/// Who opened the channel connection (`observe.hello.client`), for topics that need a Session owner.
struct ObservationClientIdentity: Sendable, Hashable {
    let kind: String
    let instanceID: String
}

struct ObservationTopicRegistry: Sendable {
    private let descriptors: [ObservationTopicDescriptor]
    private let byName: [String: Int]

    init(_ descriptors: [ObservationTopicDescriptor]) {
        self.descriptors = descriptors
        var byName: [String: Int] = [:]
        for (index, descriptor) in descriptors.enumerated() where byName[descriptor.name] == nil {
            byName[descriptor.name] = index
        }
        self.byName = byName
    }

    func descriptor(named name: String) -> ObservationTopicDescriptor? {
        byName[name].map { descriptors[$0] }
    }

    var all: [ObservationTopicDescriptor] { descriptors }

    /// Only the named topics: what a connection with a narrower policy (Trail Mobile) may see.
    func restricted(to names: Set<String>) -> ObservationTopicRegistry {
        ObservationTopicRegistry(descriptors.filter { names.contains($0.name) })
    }
}

/// What one channel connection needs from the daemon: the shared hub, the topics and the boot id
/// that `observe.welcome` announces.
struct DaemonObservationChannelContext: Sendable {
    let hub: ObservationHub
    let registry: ObservationTopicRegistry
    let daemonBootID: String

    /// The same hub with only the named topics announced and subscribable.
    func restricted(to names: Set<String>) -> DaemonObservationChannelContext {
        DaemonObservationChannelContext(
            hub: hub,
            registry: registry.restricted(to: names),
            daemonBootID: daemonBootID
        )
    }
}

// MARK: - Wave 0 topics

/// `sessions` value: `{"snapshots":[SessionSnapshot…]}`.
struct ObservationSessionsValue: Codable, Hashable, Sendable {
    let snapshots: [Components.Schemas.SessionSnapshot]
}

/// `crashes` event: `{"change":…,"crash":…}`, as `devices.crash` carries it.
struct ObservationCrashEvent: Codable, Hashable, Sendable {
    let change: String
    let crash: Components.Schemas.CrashSummary
}

extension ObservationTopicRegistry {
    private static let logger = TrailLogger(.daemon, "observations")

    /// The wave-0 topics, each wrapping the source the per-topic WebSocket routes use today and
    /// producing the same payload objects they send. Every client speaks the daemon's own protocol
    /// (the channel accepts no other), so one payload serves them all.
    static func standard(application: DaemonApplication) -> ObservationTopicRegistry {
        ObservationTopicRegistry(
            [
                devices(application: application),
                sessions(application: application),
                applicationContext(application: application),
                crashes(application: application),
            ]
                + perceptionTopics(application: application)
                + screenTopics(application: application)
                + foldTopics(application: application)
                + toolTopics(application: application)
                + permissionTopics(application: application)
                + screenReaderTopics(application: application)
                + [
                    networkCondition(application: application),
                    location(application: application),
                    locationPlaces(application: application),
                    deepLinks(application: application),
                ]
                + appDataTopics(application: application)
                + [
                    camera(application: application),
                    microphone(application: application),
                    microphonePresets(application: application),
                    microphoneInputLevel(application: application),
                    microphoneDriver(application: application),
                    soundOutput(application: application),
                    hostCameras(application: application),
                    screenGeometry(application: application),
                    locationTrip(application: application),
                    locationTripPath(application: application),
                    scenarioRun(application: application),
                    deviceDrivers(application: application),
                    captures(application: application),
                    deviceArt(application: application),
                    quitSettings(application: application),
                    captureSettings(application: application),
                    platformSetup(application: application),
                    hostReadiness(application: application),
                    toolsets(application: application),
                    networkSharing(application: application),
                    commandLink(application: application),
                    applications(application: application),
                    regional(application: application),
                    rotationLock(application: application),
                    devicePairings(application: application),
                    physicalDevicePreferences(application: application),
                    adbLocalNetworkBlocked(application: application),
                    adbServerRestartOffered(application: application),
                ]
        )
    }

    static func devices(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "devices",
            topicClass: .state,
            scope: .global,
        ) { _, _ in
            StateObservationFeed<Components.Schemas.DeviceListResponse> {
                Self.relay(bufferingNewest: true) { continuation in
                    // One device observation per shared observation: the hub fans it out. Who
                    // holds each device (`holder`) changes apart from discovery: a holder or stopping change
                    // re-projects the last snapshot without a new discovery, and the hub drops
                    // a catalog that did not change.
                    let holderChanges = application.deviceProjectionChanges()
                    let subscription = try await application.openDeviceObservation()
                    let (wakes, wake) = AsyncStream<DeviceDiscoverySnapshot?>.makeStream()
                    let relays = [
                        Task {
                            for await snapshot in subscription.updates { wake.yield(snapshot) }
                            wake.finish()
                        },
                        Task {
                            for await _ in holderChanges { wake.yield(nil) }
                        },
                    ]
                    defer { relays.forEach { $0.cancel() } }
                    do {
                        var last = subscription.initial
                        continuation.yield(try await Self.deviceCatalog(last, application: application))
                        for await next in wakes {
                            try Task.checkCancellation()
                            if let next { last = next }
                            continuation.yield(try await Self.deviceCatalog(last, application: application))
                        }
                    } catch {
                        await subscription.close()
                        throw error
                    }
                    await subscription.close()
                }
            }
        }
    }

    static func sessions(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "sessions",
            topicClass: .state,
            scope: .global,
        ) { _, _ in
            StateObservationFeed<ObservationSessionsValue> {
                Self.relay(bufferingNewest: true) { continuation in
                    let subscription = try await application.openSessionObservation()
                    continuation.yield(ObservationSessionsValue(
                        snapshots: subscription.initialSnapshots.map(DaemonWireMapper.session)
                    ))
                    for await update in subscription.updates {
                        guard !Task.isCancelled else { break }
                        continuation.yield(ObservationSessionsValue(
                            snapshots: update.snapshots.map(DaemonWireMapper.session)
                        ))
                    }
                    await subscription.close()
                    try Task.checkCancellation()
                }
            }
        }
    }

    /// The owner of every Session a shared observation reads through. The daemon itself observes
    /// (the hub key has no client), so the Session never hangs on a client that already left; it
    /// is released when the feed stops. Same convention as crash capture's `traild-crash-capture`:
    /// `SessionClientKind.daemon` names an internal owner, so it never counts as someone using the
    /// device (`deviceDrivers`).
    static let observerClientInstanceID = "traild-observations"

    /// One Session per shared observation, owned by the daemon's observer.
    static func applicationContext(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "applicationContext",
            topicClass: .state,
            scope: .device,
        ) { key, _ in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The applicationContext topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            let owner = try SessionOwnerRequest(
                clientKind: .daemon,
                clientInstanceID: Self.observerClientInstanceID,
                operation: "application.context.observe",
                correlationID: "observation-application-context"
            )
            return StateObservationFeed<Components.Schemas.ApplicationContextResponse> {
                Self.relay(bufferingNewest: true) { continuation in
                    let observation = try await application.openApplicationContextObservation(
                        deviceID: deviceID,
                        owner: owner
                    )
                    do {
                        continuation.yield(try Self.applicationContextValue(observation.initial))
                        for await update in observation.updates {
                            try Task.checkCancellation()
                            continuation.yield(try Self.applicationContextValue(update))
                        }
                    } catch {
                        await observation.close()
                        throw error
                    }
                    await observation.close()
                }
            }
        }
    }

    /// Every crash as it is created or changes. On a host where no platform watches crashes the
    /// topic exists and stays silent, as the device observation stream did.
    static func crashes(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "crashes",
            topicClass: .flow,
            scope: .global,
        ) { _, _ in
            FlowObservationFeed<ObservationCrashEvent> {
                Self.relay(bufferingNewest: false) { continuation in
                    guard let changes = await application.observeCrashes() else {
                        Self.logger.debug("Crash topic opened on a host without crash capture; it stays silent")
                        await Self.waitForCancellation()
                        throw CancellationError()
                    }
                    for await change in changes {
                        try Task.checkCancellation()
                        // A crash that does not map (a contract bug) is skipped, never the feed's end.
                        do {
                            continuation.yield(ObservationCrashEvent(
                                change: DaemonWireMapper.crashChangeName(change),
                                crash: try DaemonWireMapper.crashSummary(change.report)
                            ))
                        } catch {
                            Self.logger.debug(
                                "Crash event skipped: not representable on the wire",
                                ["crash.id": .private(change.report.id), "error": .type(of: error)]
                            )
                        }
                    }
                    try Task.checkCancellation()
                }
            }
        }
    }

    // MARK: Helpers

    private static let payloadCorrelationID = "observation"

    private static func deviceCatalog(
        _ snapshot: DeviceDiscoverySnapshot,
        application: DaemonApplication
    ) async throws -> Components.Schemas.DeviceListResponse {
        // The use axis and the clients are read from memory at each projection: a use or client
        // change re-projects the last discovery without a new one.
        try DaemonWireMapper.deviceList(
            snapshot,
            correlationID: payloadCorrelationID,
            protocolVersion: .current,
            holders: application.deviceHolders(in: snapshot),
            stopping: application.stoppingDeviceIDs(),
            usage: await application.deviceUsageProjection()
        )
    }

    private static func applicationContextValue(
        _ result: DaemonApplicationContextResult
    ) throws -> Components.Schemas.ApplicationContextResponse {
        try DaemonWireMapper.applicationContext(
            result,
            correlationID: payloadCorrelationID,
            protocolVersion: .current
        )
    }

    /// Runs `produce` in a task that lives as long as the stream is consumed: dropping or
    /// cancelling the consumer cancels it, and its end (normal or thrown) finishes the stream.
    static func relay<Value: Sendable>(
        bufferingNewest: Bool,
        _ produce: @escaping @Sendable (AsyncThrowingStream<Value, any Error>.Continuation) async throws -> Void
    ) -> AsyncThrowingStream<Value, any Error> {
        let (stream, continuation) = AsyncThrowingStream<Value, any Error>.makeStream(
            bufferingPolicy: bufferingNewest ? .bufferingNewest(1) : .unbounded
        )
        let task = Task {
            do {
                try await produce(continuation)
                continuation.finish()
            } catch is CancellationError {
                continuation.finish()
            } catch {
                Self.logger.debug(
                    "Observation feed source ended with an error",
                    ["error.type": .type(of: error)]
                )
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    private static func waitForCancellation() async {
        let (never, keepAlive) = AsyncStream<Void>.makeStream()
        for await _ in never {}
        withExtendedLifetime(keepAlive) {}
    }
}
