import Foundation

/// The Session connection of a physical iPhone as the crash watcher sees it (T1-c): the typed device tools (process
/// list, `SystemCrashLogs` files) and the exits Trail asked for. Borrowed through
/// `DeviceSessionAccess.withPlatformConnection`; the watcher keeps the services, not the connection.
public protocol IOSDeviceCrashConnection: Sendable {
    func deviceServices() throws -> any IOSDeviceServices
    var expectedExits: IOSDeviceExpectedExits { get }
    /// Fires when Trail launched, activated or opened a URL (with the launched pid when there is one): the watcher
    /// watches that pid at once, or re-reads the process list when there is none.
    var processStarts: IOSDeviceProcessStartSignal { get }
    /// Signals when the foreground reading sees the set of application processes change (an app a tap opened).
    func applicationProcessChanges() -> AsyncStream<Void>
    /// Signals when the Session's selected application changes (the app under test gets a monitor at once).
    func selectedApplicationChanges() -> AsyncStream<Void>
    /// The Session's selected application (the app under test), read locally; nil when none or unbound.
    func selectedApplicationID() async -> String?
    /// Signals on every lock or unlock of the device (the watcher re-reads processes on it).
    func deviceLockChanges() async throws -> AsyncStream<Void>
    /// Signals when an app is installed, updated, or removed (the watcher reloads apps and re-reads processes).
    func applicationInventoryChanges() async throws -> AsyncStream<Void>
}

extension IOSDeviceCrashConnection {
    /// A connection that does not signal (a test fake): the watcher then reads processes only on its own events.
    public var processStarts: IOSDeviceProcessStartSignal { IOSDeviceProcessStartSignal() }
    public func applicationProcessChanges() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    public func selectedApplicationChanges() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    public func selectedApplicationID() async -> String? { nil }
    public func deviceLockChanges() async throws -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    public func applicationInventoryChanges() async throws -> AsyncStream<Void> { AsyncStream { $0.finish() } }
}

/// `selectedApplicationID()` comes from `IOSDeviceLogsConnection`, and `applicationInventoryChanges()` comes from
/// `ApplicationInventoryChangeObserving` (one witness each).
extension IOSDeviceSessionConnection: IOSDeviceCrashConnection {
    public func applicationProcessChanges() -> AsyncStream<Void> {
        sharedReads?.applicationProcessChanges() ?? AsyncStream { $0.finish() }
    }

    public func selectedApplicationChanges() -> AsyncStream<Void> {
        sessionBinding.selectionChanges()
    }
}
