import TrailRuntime

struct NetworkEventStreamOpened: Sendable, Hashable {
    let streamID: String
    let trafficID: String
    let session: SessionSnapshot
}

struct NetworkEventStreamRelease: Sendable, Hashable {
    let streamID: String
    let trafficID: String
    let deviceID: DeviceID
    let sessionID: String
    let reason: NetworkEventStreamCloseReason
}

actor NetworkEventStreamController {
    typealias CloseObserver = @Sendable (String) async -> Void

    let opened: NetworkEventStreamOpened

    private let connectionID: String
    private let openedSession: DaemonRuntimeService.OpenedSession
    private let broker: NetworkEventBroker
    private let subscription: NetworkEventBroker.Subscription
    private let onClose: CloseObserver
    private var release: NetworkEventStreamRelease?

    init(
        connectionID: String,
        streamID: String,
        trafficID: String,
        openedSession: DaemonRuntimeService.OpenedSession,
        broker: NetworkEventBroker,
        subscription: NetworkEventBroker.Subscription,
        onClose: @escaping CloseObserver
    ) {
        self.connectionID = connectionID
        self.openedSession = openedSession
        self.broker = broker
        self.subscription = subscription
        self.onClose = onClose
        opened = NetworkEventStreamOpened(
            streamID: streamID,
            trafficID: trafficID,
            session: openedSession.snapshot
        )
    }

    func next() async -> NetworkEventDelivery? {
        await subscription.subscriber.next()
    }

    @discardableResult
    func close(reason: NetworkEventStreamCloseReason) async -> NetworkEventStreamRelease {
        if let release { return release }
        await broker.unsubscribe(subscription, reason: reason)
        await openedSession.handle.close()
        let terminal = NetworkEventStreamRelease(
            streamID: opened.streamID,
            trafficID: opened.trafficID,
            deviceID: opened.session.deviceID,
            sessionID: opened.session.sessionID,
            reason: reason
        )
        release = terminal
        await onClose(connectionID)
        return terminal
    }
}
