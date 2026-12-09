public protocol PlatformScreenStreamSubscription: Sendable {
    /// Returns nil only after an orderly close/cancellation. Failed terminals declare whether the
    /// shared producer generation or only this subscriber became invalid. Implementations must
    /// resume a pending call when cancelled and must never retain an unbounded event queue.
    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent?

    /// Coalesces repeated requests and forces a decoder synchronization point when supported.
    func requestKeyframe()

    /// Synchronously signals cancellation. Repeated calls are idempotent.
    func cancel()

    /// The codec every chunk of this subscription carries, known before the first one: the
    /// daemon announces it in `stream.opened`.
    var codec: ScreenStreamCodec { get }
}

public extension PlatformScreenStreamSubscription {
    var codec: ScreenStreamCodec { .h264 }
}

public protocol ScreenStreamOutputConnection: DeviceSessionConnection {
    func openScreenStream() async throws -> any PlatformScreenStreamSubscription
}
