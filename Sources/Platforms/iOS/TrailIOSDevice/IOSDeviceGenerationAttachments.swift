import Synchronization

/// State a tool provider keeps for exactly one Session generation, owned by that generation's connection (
/// no global registry, no cache beside the Session). It lives and dies with the connection, so a new generation starts
/// empty and nothing needs to remember to clean it.
///
/// The connection is the only owner; providers reach it through the connection they borrow
/// (`DeviceSessionAccess` / `PassiveSessionAccess.withPlatformConnection`) and never keep it.
public final class IOSDeviceGenerationAttachments: Sendable {
    private let values = Mutex<[ObjectIdentifier: any Sendable]>([:])

    public init() {}

    /// The attachment of type `Value` when one was already created; never creates it.
    public func existing<Value: AnyObject & Sendable>(_ type: Value.Type = Value.self) -> Value? {
        values.withLock { $0[ObjectIdentifier(type)] as? Value }
    }

    /// The attachment of type `Value`, created by `create` on first use.
    public func value<Value: AnyObject & Sendable>(
        _ type: Value.Type = Value.self,
        create: () -> Value
    ) -> Value {
        values.withLock { values in
            let key = ObjectIdentifier(type)
            if let existing = values[key] as? Value { return existing }
            let made = create()
            values[key] = made
            return made
        }
    }
}
