import Foundation
import Synchronization
import TrailRuntime
import TrailTools
import TrailAPITypes

/// The screen trees as observation topics. Each one is the same finite read its REST route does,
/// run once per shared observation through a Session the daemon's observer leases only for the
/// length of each read, and read again when the screen may have changed:
///
/// - Android Emulator: on the Runner's accessibility-event push (`runner.ui.changed`).
/// - iOS Simulator: on every framebuffer frame SimulatorKit reports (it reports only redraws).
///
/// Both with a 5 s safety read, and never faster than `intervalMs` apart (an animation redraws
/// every frame); a still screen is not read.
///
/// - `perception` (device, state): `POST /v0/perception-snapshots`, canonical projection.
///   Params: `applicationId` (required), `intervalMs`.
/// - `accessibilityTree` (device, state): `POST /v0/accessibility-trees`.
///   Params: `detail` (`standard` | `full`, default `standard`), `applicationId`, `include`
///   (comma-separated layers, in `AccessibilityTreeLayer` declaration order), `intervalMs`.
///
/// `intervalMs` is the least time between two reads: clamped to 250...2000, 250 when absent (the
/// Desktop's fastest cadence). The parameters are part of the shared observation's key, so two
/// clients that send the same ones share one read.
extension ObservationTopicRegistry {
    static func perceptionTopics(application: DaemonApplication) -> [ObservationTopicDescriptor] {
        [
            perception(application: application),
            accessibilityTree(application: application),
        ]
    }

    static let perceptionTopicName = "perception"
    static let accessibilityTreeTopicName = "accessibilityTree"

    private static func perception(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: perceptionTopicName,
            topicClass: .state,
            scope: .device,
        ) { key, client in
            try TreeTopicParameters.reject(key, allowing: ["applicationId", "intervalMs"])
            let interval = try TreeTopicParameters.interval(key)
            guard let applicationID = key.parameters["applicationId"] else {
                throw TreeTopicParameters.invalid("applicationId", "The perception topic needs an application.")
            }
            let request = try PerceptionRequest(applicationID: applicationID)
            let owner = try SessionOwnerRequest(
                clientKind: .daemon,
                clientInstanceID: Self.observerClientInstanceID,
                operation: "perception.snapshot.observe",
                correlationID: "observation-perception"
            )
            let memory = PerceptionObservationMemory()
            return try await Self.screenTreeTopic(
                name: Self.perceptionTopicName,
                interval: interval,
                signaledOn: [.androidEmulator, .iOSSimulator, .iOSDevice],
                signaledReadSpacing: interval,
                pollException: ObservationPollExceptions.iOSDeviceScreenTree,
                application: application,
                signalOperation: "perception.snapshot.observe-changes"
            ) { deviceID, _ in
                let snapshot = try await application.capturePerceptionSnapshot(
                    deviceID: deviceID,
                    owner: owner,
                    request: request
                )
                return memory.settle(try DaemonWireMapper.perceptionSnapshot(
                    snapshot,
                    correlationID: "observation",
                    protocolVersion: .current
                ))
            }.makeFeed(key, client)
        }
    }

    private static func accessibilityTree(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: accessibilityTreeTopicName,
            topicClass: .state,
            scope: .device,
        ) { key, client in
            try TreeTopicParameters.reject(key, allowing: ["detail", "applicationId", "include", "intervalMs"])
            let interval = try TreeTopicParameters.interval(key)
            let options = try TrailTools.AccessibilityTreeOptions(
                detail: try TreeTopicParameters.detail(key),
                applicationID: key.parameters["applicationId"],
                layers: try TreeTopicParameters.layers(key)
            )
            let owner = try SessionOwnerRequest(
                clientKind: .daemon,
                clientInstanceID: Self.observerClientInstanceID,
                operation: "tools.accessibility.tree.observe",
                correlationID: "observation-accessibility-tree"
            )
            // The tree carries no per-read identity (no snapshot id, no capture time): an
            // unchanged screen maps to equal values, which the poll and the hub drop.
            return try await Self.screenTreeTopic(
                name: Self.accessibilityTreeTopicName,
                interval: interval,
                signaledReadSpacing: interval,
                application: application,
                signalOperation: "tools.accessibility.tree.observe-changes"
            ) { deviceID, _ in
                let tree = try await application.captureAccessibilityTree(
                    deviceID: deviceID,
                    options: options,
                    owner: owner
                )
                return try DaemonWireMapper.accessibilityTree(
                    tree,
                    correlationID: "observation",
                    protocolVersion: .current
                )
            }.makeFeed(key, client)
        }
    }
}

extension ObservationTopicRegistry {
    /// How long a screen tree topic goes without a read when no signal comes, on a platform that
    /// signals screen changes. A net for an event the Runner did not send.
    static let screenTreeSafetyInterval: Duration = .seconds(5)

    /// A topic about what is on screen: read on the device's screen change signal where the
    /// platform has one (`ScreenContentChangeObserving`, with a `signaledSafetyInterval` net),
    /// else every `interval`. On a platform in `constantOn` the reading cannot change while the
    /// device runs (no reader there answers anything but a constant): no timer, only the first
    /// read and recoveries.
    static func screenTreeTopic<Value: Codable & Hashable & Sendable>(
        name: String,
        interval: Duration,
        signaledSafetyInterval: Duration = screenTreeSafetyInterval,
        unsignaledInterval: Duration? = nil,
        signaledOn: Set<DeviceNamespace> = [.androidEmulator, .iOSSimulator],
        constantOn: Set<DeviceNamespace> = [],
        signaledReadSpacing: Duration = .zero,
        pollException: ObservationPollExceptions.Entry? = nil,
        application: DaemonApplication,
        signalOperation: String,
        read: @escaping @Sendable (DeviceID, ObservationKey) async throws -> Value
    ) -> ObservationTopicDescriptor {
        screenTreeTopic(
            name: name,
            interval: interval,
            signaledSafetyInterval: signaledSafetyInterval,
            unsignaledInterval: unsignaledInterval,
            signaledOn: signaledOn,
            constantOn: constantOn,
            signaledReadSpacing: signaledReadSpacing,
            pollException: pollException,
            signalOperation: signalOperation,
            signals: { deviceID, owner in
                try await application.observeScreenContentChanges(deviceID: deviceID, owner: owner)
            },
            recoveries: { application.deviceAvailabilityChanges() },
            read: read
        )
    }

    /// `screenTreeTopic` with its signal source and recoveries injected: `signals` opens the
    /// device's change signal for a namespace in `signaledOn`, under the observer's `owner`.
    static func screenTreeTopic<Value: Codable & Hashable & Sendable>(
        name: String,
        interval: Duration,
        signaledSafetyInterval: Duration = screenTreeSafetyInterval,
        unsignaledInterval: Duration? = nil,
        signaledOn: Set<DeviceNamespace> = [.androidEmulator, .iOSSimulator],
        constantOn: Set<DeviceNamespace> = [],
        signaledReadSpacing: Duration = .zero,
        pollException: ObservationPollExceptions.Entry? = nil,
        signalOperation: String,
        signals: @escaping @Sendable (DeviceID, SessionOwnerRequest) async throws -> AsyncStream<Void>,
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
            let signaled = signaledOn.contains(deviceID.namespace)
            let owner = try SessionOwnerRequest(
                clientKind: .daemon,
                clientInstanceID: Self.observerClientInstanceID,
                operation: signalOperation,
                correlationID: "observation-screen-changes"
            )
            return try await Self.signaledDeviceTopic(
                name: name,
                safetyInterval: constantOn.contains(deviceID.namespace)
                    ? nil
                    : (signaled ? signaledSafetyInterval : interval),
                unsignaledInterval: signaled ? unsignaledInterval : nil,
                debounce: .milliseconds(50),
                // An animation (or a blinking caret) redraws every frame: never read faster than
                // the topic's own cadence.
                minimumReadSpacing: signaled ? signaledReadSpacing : .zero,
                // The exception is the unsignaled cadence: only where a signal can go down.
                pollException: signaled && unsignaledInterval != nil ? pollException : nil,
                signals: { deviceID, _ in
                    // No signal on this platform: a stream that never yields nor ends, so the
                    // interval reads and nothing retries opening a source that does not exist.
                    guard signaled else { return AsyncStream { _ in } }
                    return try await signals(deviceID, owner)
                },
                recoveries: recoveries,
                read: read
            ).makeFeed(key, client)
        }
    }

}

/// The parameters the tree topics read from the observation key.
private enum TreeTopicParameters {
    static let defaultInterval = 250
    static let intervalRange = 250...2_000

    static func interval(_ key: ObservationKey) throws -> Duration {
        guard let raw = key.parameters["intervalMs"] else { return .milliseconds(defaultInterval) }
        guard let value = Int(raw) else {
            throw invalid("intervalMs", "The observation interval must be a whole number of milliseconds.")
        }
        return .milliseconds(min(max(value, intervalRange.lowerBound), intervalRange.upperBound))
    }

    static func detail(_ key: ObservationKey) throws -> TrailTools.AccessibilityTreeDetail {
        guard let raw = key.parameters["detail"] else { return .standard }
        guard let detail = TrailTools.AccessibilityTreeDetail(rawValue: raw) else {
            throw invalid("detail", "Unknown accessibility tree detail.")
        }
        return detail
    }

    /// Layers are comma-separated. Clients send them in declaration order so equal sets share
    /// one observation key; any order is accepted here.
    static func layers(_ key: ObservationKey) throws -> Set<TrailTools.AccessibilityTreeLayer> {
        guard let raw = key.parameters["include"], !raw.isEmpty else { return [] }
        var layers: Set<TrailTools.AccessibilityTreeLayer> = []
        for name in raw.split(separator: ",", omittingEmptySubsequences: false) {
            guard let layer = TrailTools.AccessibilityTreeLayer(rawValue: String(name)) else {
                throw invalid("include", "Unknown accessibility tree layer.")
            }
            layers.insert(layer)
        }
        return layers
    }

    /// An unknown parameter would only split the shared observation; it is refused instead.
    static func reject(_ key: ObservationKey, allowing allowed: Set<String>) throws {
        if let unknown = key.parameters.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw invalid(unknown, "The topic does not take this parameter.")
        }
    }

    static func invalid(_ parameter: String, _ message: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: message,
            details: [.init(key: "field", value: "params.\(parameter)")]
        )
    }
}

/// The last perception value one shared observation emitted.
///
/// Every snapshot gets a fresh `snapshotId` and capture time, so two reads of an unchanged
/// screen never encode to the same bytes. When everything else a reader sees is the same (every
/// element and every other field, compared exactly) the read answers the value already emitted,
/// so the poll drops it and the hub never re-sends the tree. The element compare costs far less
/// than the read that produced them.
private final class PerceptionObservationMemory: Sendable {
    private let last = Mutex<Components.Schemas.PerceptionSnapshotResponse?>(nil)

    func settle(_ next: Components.Schemas.PerceptionSnapshotResponse) -> Components.Schemas.PerceptionSnapshotResponse {
        last.withLock { last in
            if let previous = last, Self.sameScreen(previous, next) { return previous }
            last = next
            return next
        }
    }

    private static func sameScreen(
        _ lhs: Components.Schemas.PerceptionSnapshotResponse,
        _ rhs: Components.Schemas.PerceptionSnapshotResponse
    ) -> Bool {
        lhs.semanticFingerprint == rhs.semanticFingerprint
            && lhs.elements == rhs.elements
            && lhs.sessionId == rhs.sessionId
            && lhs.generation == rhs.generation
            && lhs.mutationSequence == rhs.mutationSequence
            && lhs.projection == rhs.projection
            && lhs.deviceId == rhs.deviceId
            && lhs.applicationId == rhs.applicationId
            && lhs.geometry == rhs.geometry
            && lhs.quality == rhs.quality
            && lhs.truncated == rhs.truncated
            && lhs.truncationReason == rhs.truncationReason
            && lhs.omittedElementCount == rhs.omittedElementCount
            && lhs.readiness == rhs.readiness
            && lhs.keyboardVisible == rhs.keyboardVisible
            && lhs.offscreen == rhs.offscreen
            && lhs.presence == rhs.presence
    }
}
