import TrailRuntime

/// Supervised ownership for a screen-stream bootstrap that may ignore task cancellation.
///
/// The provider still owns completing its asynchronous open. This object lets disconnect and
/// daemon shutdown fence the late result and wait until that result has been closed exactly once
/// before Runtime shutdown proceeds.
actor PendingScreenStreamOpen {
    nonisolated let connectionID: String
    nonisolated let deviceID: DeviceID

    private var requestedTermination: SessionHoldReleaseReason?
    /// Ends an open that waits on its own (a watch-only stream waiting for a Session) when the
    /// termination is requested.
    private var onTermination: (@Sendable () -> Void)?
    private var completed = false
    private var completionWaiters: [CheckedContinuation<Void, Never>] = []

    init(connectionID: String, deviceID: DeviceID) {
        self.connectionID = connectionID
        self.deviceID = deviceID
    }

    func requestTermination(_ reason: SessionHoldReleaseReason) {
        if requestedTermination == nil {
            requestedTermination = reason
            onTermination?()
            onTermination = nil
        }
    }

    /// Runs `cancel` when the termination is requested, at once if it already was.
    func cancelOnTermination(_ cancel: @escaping @Sendable () -> Void) {
        if requestedTermination != nil {
            cancel()
        } else {
            onTermination = cancel
        }
    }

    func terminationReason() -> SessionHoldReleaseReason? {
        requestedTermination
    }

    func complete() {
        guard !completed else { return }
        completed = true
        let waiters = completionWaiters
        completionWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitUntilComplete() async {
        guard !completed else { return }
        await withCheckedContinuation { continuation in
            completionWaiters.append(continuation)
        }
    }
}
