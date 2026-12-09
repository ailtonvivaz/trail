import Foundation
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    static let devicePairingsTopicName = "devicePairings"

    /// `devicePairings` (global, state): every pairing attempt of a physical device that is running or
    /// ended in the last minute, pushed by the platform adapter at each state change. A snapshot on
    /// subscribing, then one value per change; nothing is read on a timer. The value carries no code
    /// and no QR payload: `PhysicalDevicePairing` has no field for either.
    static func devicePairings(application: DaemonApplication) -> ObservationTopicDescriptor {
        devicePairings(
            changes: { application.physicalDevicePairingChanges() },
            read: {
                DaemonWireMapper.physicalDevicePairings(
                    await application.physicalDevicePairings(),
                    correlationID: "observation",
                    protocolVersion: .current
                )
            }
        )
    }

    /// `devicePairings(application:)` with the change signal and the read injected, so the topic is
    /// testable without an adapter.
    static func devicePairings(
        changes: @escaping @Sendable () -> AsyncStream<Void>,
        read: @escaping @Sendable () async throws -> Components.Schemas.PhysicalDevicePairingsResponse
    ) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: devicePairingsTopicName,
            topicClass: .state,
            scope: .global,
        ) { _, _ in
            StateObservationFeed<Components.Schemas.PhysicalDevicePairingsResponse> {
                Self.relay(bufferingNewest: true) { continuation in
                    // Subscribe before the first read, so no change falls between the two; a host
                    // without a pairing adapter never signals and still gets its (empty) snapshot.
                    let signals = changes()
                    var last = try await read()
                    continuation.yield(last)
                    for await _ in signals {
                        try Task.checkCancellation()
                        // The adapter's stream also signals at once, and a change may show nothing
                        // new in the list: only a different list is pushed.
                        let next = try await read()
                        guard next != last else { continue }
                        last = next
                        continuation.yield(next)
                    }
                    try Task.checkCancellation()
                }
            }
        }
    }

    static func adbServerRestartOffered(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "adbServerRestartOffered",
            topicClass: .state,
            scope: .global,
        ) { _, _ in
            StateObservationFeed<Bool> {
                Self.relay(bufferingNewest: true) { continuation in
                    let signals = application.adbLocalNetworkEvidenceChanges()
                    var offered = await application.isADBServerRestartOffered()
                    continuation.yield(offered)
                    for await _ in signals {
                        try Task.checkCancellation()
                        let next = await application.isADBServerRestartOffered()
                        guard next != offered else { continue }
                        offered = next
                        continuation.yield(next)
                    }
                    try Task.checkCancellation()
                }
            }
        }
    }

    static func adbLocalNetworkBlocked(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "adbLocalNetworkBlocked",
            topicClass: .state,
            scope: .global,
        ) { _, _ in
            StateObservationFeed<Bool> {
                Self.relay(bufferingNewest: true) { continuation in
                    let signals = application.adbLocalNetworkEvidenceChanges()
                    var blocked = await application.isADBLocalNetworkBlocked()
                    continuation.yield(blocked)
                    for await _ in signals {
                        try Task.checkCancellation()
                        let next = await application.isADBLocalNetworkBlocked()
                        guard next != blocked else { continue }
                        blocked = next
                        continuation.yield(next)
                    }
                    try Task.checkCancellation()
                }
            }
        }
    }

}
