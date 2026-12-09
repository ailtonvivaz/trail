import Foundation

/// What a Session shows the connection of its own generation, so platform policy that needs the Session (which
/// app is under test, whether the person confirmed) lives in the platform connection without that connection
/// ever holding a lease. The closures answer for the generation the connection was created for: after the
/// generation ends they throw the stale-Session error / answer nil.
public struct SessionConnectionContext: Sendable {
    /// The Session's selected application (the app under test), nil when none is selected.
    public let selectedApplicationID: @Sendable () async -> String?
    /// `DeviceSessionAccess.requireConfirmation` for this Session: returns when the effect was confirmed earlier in
    /// the Session or on this call (`SessionCallConfirmation.isConfirmed`), throws `confirmation_required` otherwise.
    public let requireConfirmation: @Sendable (ConfirmationRequest) async throws -> Void
    /// Signals each time the selected application changes (a device watcher that ranks the app under test first,
    /// such as the iPhone crash watch, re-ranks on it without reading the device).
    public let selectionChanges: @Sendable () -> AsyncStream<Void>

    public init(
        selectedApplicationID: @escaping @Sendable () async -> String?,
        requireConfirmation: @escaping @Sendable (ConfirmationRequest) async throws -> Void,
        selectionChanges: @escaping @Sendable () -> AsyncStream<Void> = { AsyncStream { $0.finish() } }
    ) {
        self.selectedApplicationID = selectedApplicationID
        self.requireConfirmation = requireConfirmation
        self.selectionChanges = selectionChanges
    }
}

/// A connection whose policy needs the Session: the Runtime calls `bindSession` once, right after the adapter
/// created the connection and before the readiness fence. Until then the connection must fail closed.
public protocol SessionContextBindingConnection: DeviceSessionConnection {
    func bindSession(_ context: SessionConnectionContext)
}

/// Whether the person confirmed the operation in flight (CLI `--confirm`, MCP `confirm: true`, the Desktop dialog
/// answered). A surface sets it around the call; the Session's confirmation reads it.
public enum SessionCallConfirmation {
    @TaskLocal public static var isConfirmed = false
}
