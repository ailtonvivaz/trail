import TrailIOSDevice
import TrailRuntime
import TrailTools

/// The one way a physical-iPhone Tool provider borrows the Session's platform connection.
///
/// `SessionSlot` decides what a failure of a borrow does to the Session from the error it sees LEAVING the borrow:
/// a raw `IOSDeviceServiceFailure` becomes `runnerUnavailable` there and retires the Session, while a `TrailError`
/// marked `generationIntact` (what `IOSDeviceFailureContainment` produces for everything but a lost tunnel) lets it
/// go on. Translating after the borrow is too late, so the translation runs INSIDE it: `body` throws, `map` turns the
/// failure into the `TrailError` the Session layer must see, and only that leaves the borrow.
///
/// Cancellation and a `TrailError` thrown by `body` keep their meaning (every mapping in this module passes them
/// through).
enum IOSDeviceToolCall {
    /// How a failure of the call is told to the caller; runs inside the borrow.
    typealias ErrorMapping = @Sendable (any Error) -> any Error

    /// Runs `body` on the lease holder's platform connection, mapping any failure inside the borrow.
    static func run<Connection: Sendable, Value: Sendable>(
        _ access: DeviceSessionAccess,
        as type: Connection.Type,
        map: @escaping ErrorMapping,
        _ body: @escaping @Sendable (Connection) async throws -> Value
    ) async throws -> Value {
        try await access.withPlatformConnection(as: type) { connection in
            do {
                return try await body(connection)
            } catch {
                throw map(error)
            }
        }
    }

    /// The same for a passive access: no lease, a failure never retires the generation, but the caller still
    /// gets the translated `TrailError`.
    static func run<Connection: Sendable, Value: Sendable>(
        _ access: PassiveSessionAccess,
        as type: Connection.Type,
        map: @escaping ErrorMapping,
        _ body: @escaping @Sendable (Connection) async throws -> Value
    ) async throws -> Value {
        try await access.withPlatformConnection(as: type) { connection in
            do {
                return try await body(connection)
            } catch {
                throw map(error)
            }
        }
    }

    /// A device-state tool: the failure is told by `IOSDeviceStateToolsErrors`.
    /// - Parameter kind: what the call does to the device, which decides what a timeout means.
    static func run<Connection: Sendable, Value: Sendable>(
        _ context: ToolSessionContext,
        as type: Connection.Type,
        capability: ToolCapabilityID,
        operation: String,
        missing: IOSDeviceStateToolsErrors.MissingService,
        kind: IOSDeviceCallKind,
        _ body: @escaping @Sendable (Connection) async throws -> Value
    ) async throws -> Value {
        let deviceID = context.deviceID
        return try await run(
            context.access,
            as: type,
            map: { error in
                IOSDeviceStateToolsErrors.map(
                    error,
                    capability: capability,
                    operation: operation,
                    missing: missing,
                    deviceID: deviceID,
                    kind: kind
                )
            },
            body
        )
    }

    /// A log tool: the failure is told by `IOSDeviceLogsErrors`.
    static func run<Connection: Sendable, Value: Sendable>(
        _ context: ToolSessionContext,
        as type: Connection.Type,
        logsOperation operation: String,
        _ body: @escaping @Sendable (Connection) async throws -> Value
    ) async throws -> Value {
        let deviceID = context.deviceID
        return try await run(
            context.access,
            as: type,
            map: { IOSDeviceLogsErrors.map($0, operation: operation, deviceID: deviceID) },
            body
        )
    }
}
