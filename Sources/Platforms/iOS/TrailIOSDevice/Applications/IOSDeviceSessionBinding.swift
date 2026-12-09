import Foundation
import Synchronization
import TrailRuntime

/// The exits Trail asked for on this generation (`terminate`, relaunch, uninstall, reset): the application policy's
/// `willTerminate` writes here just before it ends a process, and the crash watcher reads it so that exit is not
/// reported as a crash. The traild's own `ExpectedExitBook` covers the operations it wraps; this covers the
/// signals the connection sends inside one.
public final class IOSDeviceExpectedExits: Sendable {
    /// How long after the request an exit of the app still counts as asked for.
    public static let window: TimeInterval = 30

    private let requests = Mutex<[String: Date]>([:])
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    public func willTerminate(_ applicationID: String) {
        requests.withLock { $0[applicationID] = now() }
    }

    /// Whether an exit of `applicationID` at `date` was asked for. An exit seen a moment before the request was
    /// recorded (clock skew) still counts.
    public func covers(applicationID: String, at date: Date) -> Bool {
        guard let asked = requests.withLock({ $0[applicationID] }) else { return false }
        return date >= asked.addingTimeInterval(-1) && date <= asked.addingTimeInterval(Self.window)
    }
}

/// Holds what the Session shows this generation (`SessionConnectionContext`) and turns it into the application
/// policy. Fail closed until bound: no app under test, nothing confirmable, so a missing binding can
/// never act on a device.
final class IOSDeviceSessionBinding: Sendable {
    private let context = Mutex<SessionConnectionContext?>(nil)

    func bind(_ context: SessionConnectionContext) {
        self.context.withLock { $0 = context }
    }

    /// The Session's selected application; nil before the Runtime binds the context or with none selected.
    /// Signals each time the Session's selected application changes; ends at once before the Runtime binds.
    func selectionChanges() -> AsyncStream<Void> {
        guard let context = context.withLock({ $0 }) else { return AsyncStream { $0.finish() } }
        return context.selectionChanges()
    }

    func selectedApplicationID() async -> String? {
        guard let context = context.withLock({ $0 }) else { return nil }
        return await context.selectedApplicationID()
    }

    func policy(expectedExits: IOSDeviceExpectedExits) -> IOSDeviceApplicationPolicy {
        IOSDeviceApplicationPolicy(
            isUnderTest: { [self] bundleIdentifier in
                guard let context = context.withLock({ $0 }) else { return false }
                return await context.selectedApplicationID() == bundleIdentifier
            },
            confirm: { [self] request in
                guard let context = context.withLock({ $0 }) else {
                    throw TrailError.confirmationRequired(request)
                }
                try await context.requireConfirmation(request)
            },
            willTerminate: { bundleIdentifier in expectedExits.willTerminate(bundleIdentifier) }
        )
    }
}
