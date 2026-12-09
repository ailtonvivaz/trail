import Synchronization
import TrailRuntime

/// Connection-scoped ownership of exactly one Runtime Session handle.
///
/// A controller has no acquire or reconnect operation. The first terminal reason wins and every
/// caller awaits the same explicit close task.
final class SessionHoldController: Sendable {
    typealias CloseObserver = @Sendable (String) async -> Void

    private struct CloseState: Sendable {
        var task: Task<SessionHoldRelease, Never>?
    }

    let connectionID: String
    let snapshot: SessionSnapshot

    private let handle: SessionHandle
    private let onClose: CloseObserver
    private let closeState = Mutex(CloseState())

    init(
        connectionID: String,
        openedSession: DaemonRuntimeService.OpenedSession,
        onClose: @escaping CloseObserver
    ) {
        self.connectionID = connectionID
        self.snapshot = openedSession.snapshot
        self.handle = openedSession.handle
        self.onClose = onClose
    }

    /// Performs the functional readiness check on the exact lease owned by this connection.
    func ping() async throws -> SessionPingReceipt {
        try await handle.access.ping()
    }

    func close(reason: SessionHoldReleaseReason) async -> SessionHoldRelease {
        let task = closeState.withLock { state -> Task<SessionHoldRelease, Never> in
            if let task = state.task {
                return task
            }

            let connectionID = self.connectionID
            let deviceID = handle.access.deviceID
            let sessionID = handle.access.sessionID
            let handle = self.handle
            let onClose = self.onClose
            let task = Task {
                await handle.close()
                await onClose(connectionID)
                return SessionHoldRelease(
                    connectionID: connectionID,
                    deviceID: deviceID,
                    sessionID: sessionID,
                    reason: reason
                )
            }
            state.task = task
            return task
        }
        return await task.value
    }
}
