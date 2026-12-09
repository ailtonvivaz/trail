import Foundation
import Synchronization
import TrailAndroidEmulatorControl
import TrailAndroidShared
import TrailRuntime

/// The Session's single gRPC connection to its Emulator, opened on first use and closed by the
/// Session's teardown (after the screen stream that rides it). Every Session consumer of the
/// Emulator's gRPC (fold, sensors, and later the stream, screenshot and input) asks here, so one
/// device has one connection.
///
/// The endpoint is read once: a reboot (`adb reboot`) keeps the Emulator process, its port and its
/// token; a new Emulator process ends this generation anyway.
package final class AndroidEmulatorSessionEmulatorConnection: Sendable {
    package typealias Open = @Sendable () throws -> AndroidEmulatorConnection

    private struct State {
        var connection: AndroidEmulatorConnection?
        var closed = false
    }

    private let open: Open
    private let state = Mutex(State())

    package init(open: @escaping Open) {
        self.open = open
    }

    /// The connection of the Emulator ADB names `serial`, located through its discovery file.
    package convenience init(
        serial: String,
        discoveryDirectory: URL = AndroidEmulatorControlEndpointLocator.discoveryDirectory()
    ) {
        self.init {
            guard let endpoint = AndroidEmulatorControlEndpointLocator.endpoint(
                serial: serial,
                in: discoveryDirectory
            ) else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "The Android Emulator's control endpoint was not found. Restart the "
                        + "device from Trail.",
                    details: [
                        .init(key: "reason", value: "emulator_control_endpoint_unavailable"),
                        .init(key: "serial", value: serial),
                    ]
                )
            }
            return try AndroidEmulatorConnection(endpoint: endpoint)
        }
    }

    /// The open connection, opening it on the first call. A failure to open is not cached: the
    /// next call tries again (each consumer decides whether its own failure is permanent).
    package func connection() throws -> AndroidEmulatorConnection {
        try state.withLock { state in
            guard !state.closed else {
                throw TrailError(
                    code: .runnerUnavailable,
                    message: "The Android Emulator Session is shutting down."
                )
            }
            if let connection = state.connection { return connection }
            let made = try open()
            state.connection = made
            return made
        }
    }

    /// Closes the connection if one was opened; later `connection()` calls fail. Idempotent.
    package func close() async {
        let connection = state.withLock { state -> AndroidEmulatorConnection? in
            state.closed = true
            defer { state.connection = nil }
            return state.connection
        }
        await connection?.close()
    }
}

/// The open Session connections of this process, by device and generation, so the Tools (camera
/// scene, GPS) ride the Session's connection instead of opening their own. The adapter registers a
/// generation's connection at setup and removes it at teardown.
public final class AndroidEmulatorSessionConnections: Sendable {
    /// The adapter and the Tools of one daemon share this one.
    public static let process = AndroidEmulatorSessionConnections()

    private struct Key: Hashable {
        let deviceID: DeviceID
        let generation: UInt64
    }

    private let connections = Mutex<[Key: AndroidEmulatorSessionEmulatorConnection]>([:])

    public init() {}

    package func register(
        _ connection: AndroidEmulatorSessionEmulatorConnection,
        deviceID: DeviceID,
        generation: UInt64
    ) {
        connections.withLock { $0[Key(deviceID: deviceID, generation: generation)] = connection }
    }

    package func unregister(deviceID: DeviceID, generation: UInt64) {
        _ = connections.withLock { $0.removeValue(forKey: Key(deviceID: deviceID, generation: generation)) }
    }

    package func connection(deviceID: DeviceID, generation: UInt64) -> AndroidEmulatorSessionEmulatorConnection? {
        connections.withLock { $0[Key(deviceID: deviceID, generation: generation)] }
    }
}

extension AndroidRunnerSessionCleanup {
    /// The generation's gRPC connection to the Emulator, published in `registry` for the tools.
    /// Cleanup unregisters and closes it after the screen stream, which rides it, has shut down.
    nonisolated func attachEmulatorConnection(
        _ connection: AndroidEmulatorSessionEmulatorConnection,
        registry: AndroidEmulatorSessionConnections,
        token: GenerationToken
    ) async -> Bool {
        let accepted = await attachHostResource {
            registry.unregister(deviceID: token.deviceID, generation: token.ordinal)
            await connection.close()
        }
        guard accepted else { return false }
        registry.register(connection, deviceID: token.deviceID, generation: token.ordinal)
        return true
    }
}
