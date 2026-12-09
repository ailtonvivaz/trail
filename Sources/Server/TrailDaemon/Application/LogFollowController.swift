import TrailRuntime
import TrailTools

actor LogFollowController {
    typealias CloseObserver = @Sendable (String) async -> Void

    let connectionID: String
    let snapshot: SessionSnapshot
    let request: LogFollowRequest
    nonisolated let events: AsyncThrowingStream<LogFollowProviderEvent, any Error>

    private let handle: SessionHandle
    private let subscription: LogFollowProviderSubscription
    private let onClose: CloseObserver
    private var closeTask: Task<SessionHoldRelease, Never>?

    init(
        connectionID: String,
        opened: DaemonRuntimeService.OpenedLogFollow,
        onClose: @escaping CloseObserver
    ) {
        self.connectionID = connectionID
        self.snapshot = opened.session.snapshot
        self.request = opened.request
        self.handle = opened.session.handle
        self.subscription = opened.subscription
        self.events = opened.subscription.events
        self.onClose = onClose
    }

    func close(reason: SessionHoldReleaseReason) async -> SessionHoldRelease {
        if let closeTask { return await closeTask.value }
        let connectionID = self.connectionID
        let deviceID = handle.access.deviceID
        let sessionID = handle.access.sessionID
        let subscription = self.subscription
        let handle = self.handle
        let onClose = self.onClose
        let task = Task {
            await subscription.close()
            await handle.close()
            await onClose(connectionID)
            return SessionHoldRelease(
                connectionID: connectionID,
                deviceID: deviceID,
                sessionID: sessionID,
                reason: reason
            )
        }
        closeTask = task
        return await task.value
    }
}
