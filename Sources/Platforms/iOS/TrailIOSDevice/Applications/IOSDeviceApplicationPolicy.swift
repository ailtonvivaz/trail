import Foundation
import Synchronization
import TrailRuntime

/// The two rules the provider needs the Session layer for. The provider is mechanism plus these
/// two questions; who the app under test is and how a person confirms live above the connection (the Session owns
/// both), so they come in as closures.
public struct IOSDeviceApplicationPolicy: Sendable {
    /// Whether `bundleIdentifier` is the app under test (the Session's selected application). Trail only
    /// terminates, uninstalls and resets that app, and the ones it installed itself in this daemon run.
    public var isUnderTest: @Sendable (_ bundleIdentifier: String) async -> Bool
    /// Returns when the person confirmed `request` (this Session, or on this call), throws
    /// `TrailError.confirmationRequired(request)` otherwise. Nothing has run when it throws.
    public var confirm: @Sendable (_ request: ConfirmationRequest) async throws -> Void
    /// Called just before Trail ends a process on purpose, so the crash watcher does not read the exit as a crash
    /// (the `ExpectedExitBook`).
    public var willTerminate: @Sendable (_ bundleIdentifier: String) async -> Void

    public init(
        isUnderTest: @escaping @Sendable (String) async -> Bool,
        confirm: @escaping @Sendable (ConfirmationRequest) async throws -> Void,
        willTerminate: @escaping @Sendable (String) async -> Void = { _ in }
    ) {
        self.isUnderTest = isUnderTest
        self.confirm = confirm
        self.willTerminate = willTerminate
    }

    /// No app is under test and nothing is confirmable: the destructive operations refuse or ask.
    /// The default until the Session layer wires the real ones, so a missing wiring can never act on a device.
    public static let failClosed = IOSDeviceApplicationPolicy(
        isUnderTest: { _ in false },
        confirm: { request in throw TrailError.confirmationRequired(request) }
    )
}

/// What Trail remembers of the apps it installed in this daemon run: the artifact, for `resetApplication`,
/// and the fact that the app is Trail's to manage. In memory only: after a daemon restart a reset finds no
/// artifact and says `requires_local_artifact`.
public final class IOSDeviceInstalledArtifactBook: Sendable {
    public struct Entry: Sendable, Hashable {
        public let url: URL
        /// SHA-256 of an `.ipa`; nil for an `.app` folder (path only).
        public let sha256: String?
    }

    private let entries = Mutex<[String: Entry]>([:])

    public init() {}

    public func remember(_ bundleIdentifier: String, url: URL, sha256: String?) {
        entries.withLock { $0[bundleIdentifier] = Entry(url: url, sha256: sha256) }
    }

    public func entry(for bundleIdentifier: String) -> Entry? {
        entries.withLock { $0[bundleIdentifier] }
    }

    public func forget(_ bundleIdentifier: String) {
        entries.withLock { _ = $0.removeValue(forKey: bundleIdentifier) }
    }

    public func contains(_ bundleIdentifier: String) -> Bool {
        entries.withLock { $0[bundleIdentifier] != nil }
    }
}
