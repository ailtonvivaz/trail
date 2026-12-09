import TrailRuntime

actor PendingNetworkEventOpen {
    nonisolated let connectionID: String
    nonisolated let deviceID: DeviceID

    private var requestedTermination: NetworkEventStreamCloseReason?
    private var completed = false
    private var completionWaiters: [CheckedContinuation<Void, Never>] = []

    init(connectionID: String, deviceID: DeviceID) {
        self.connectionID = connectionID
        self.deviceID = deviceID
    }

    func requestTermination(_ reason: NetworkEventStreamCloseReason) {
        if requestedTermination == nil { requestedTermination = reason }
    }

    func terminationReason() -> NetworkEventStreamCloseReason? {
        requestedTermination
    }

    func complete() {
        guard !completed else { return }
        completed = true
        let waiters = completionWaiters
        completionWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func waitUntilComplete() async {
        guard !completed else { return }
        await withCheckedContinuation { completionWaiters.append($0) }
    }
}
