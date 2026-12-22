import Foundation
import TrailRuntime

/// The Mac output a simulator plays into. The simulator keeps the route on its own, across its
/// restarts and the daemon's.
public struct IOSSimulatorSoundRoute: Sendable {
    /// Follows the Mac's current output.
    public static let systemDefault = IOSSimulatorAudioRoute.systemDefault

    /// The output now.
    public let current: @Sendable () async throws -> String
    /// Plays into the output with this ID, live.
    public let select: @Sendable (String) async throws -> Void

    public init(
        current: @escaping @Sendable () async throws -> String,
        select: @escaping @Sendable (String) async throws -> Void
    ) {
        self.current = current
        self.select = select
    }

    public static func simulator(udid: String) -> Self {
        // CoreSimulator lookups wait on IPC: they stay on this queue, off Swift's cooperative pool.
        let queue = DispatchQueue(label: "dev.trail.ios-simulator.sound-output")
        return Self(
            current: {
                try await bounded("read") {
                    try await withCheckedThrowingContinuation { continuation in
                        queue.async {
                            continuation.resume(with: Result { try CoreSimulatorAudioPort(udid: udid).read().output })
                        }
                    }
                }
            },
            select: { uid in
                try await bounded("select") {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                        queue.async {
                            do {
                                let port = try CoreSimulatorAudioPort(udid: udid)
                                try port.routeOutput(to: uid, queue: queue) { result in
                                    // An output the simulator does not offer is replaced by one of its choosing.
                                    continuation.resume(with: result.mapError { $0 as any Error }.flatMap {
                                        Result { try check(port.read().output, is: uid) }
                                    })
                                }
                            } catch {
                                continuation.resume(throwing: error)
                            }
                        }
                    }
                }
            }
        )
    }

    private static func check(_ output: String, is wanted: String) throws {
        guard output == wanted else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The simulator does not offer that sound output.",
                details: [.init(key: "reason", value: "output_not_offered")]
            )
        }
    }

    private static func bounded<Value: Sendable>(
        _ operation: String, _ body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await withTrailTimeout(
            nanoseconds: 4_000_000_000,
            operation: "ios_simulator.sound_output.\(operation)",
            body: body
        )
    }
}
