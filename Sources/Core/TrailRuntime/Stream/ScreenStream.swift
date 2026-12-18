import Synchronization

public final class ScreenStream: Sendable {
    private struct State: Sendable {
        var closed = false
    }

    public let streamID: String
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    /// The codec every chunk carries (`PlatformScreenStreamSubscription.codec`).
    public let codec: ScreenStreamCodec
    /// Touches dispatched on the device by anyone but this stream's own lease, live, oldest
    /// dropped first when the reader lags (`ScreenTouchHub`). Ends when the stream closes. One
    /// reader.
    public let touches: AsyncStream<ScreenTouchEvent>

    private let state = Mutex(State())
    private let nextOperation: @Sendable () async throws(ScreenStreamTerminal) -> ScreenStreamEvent?
    private let keyframeOperation: @Sendable () -> Void
    private let closeOperation: @Sendable () async -> Void

    package init(
        streamID: String,
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        codec: ScreenStreamCodec = .h264,
        next: @escaping @Sendable () async throws(ScreenStreamTerminal) -> ScreenStreamEvent?,
        touches: AsyncStream<ScreenTouchEvent> = AsyncStream { $0.finish() },
        requestKeyframe: @escaping @Sendable () -> Void,
        close: @escaping @Sendable () async -> Void
    ) {
        self.streamID = streamID
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.codec = codec
        self.nextOperation = next
        self.touches = touches
        self.keyframeOperation = requestKeyframe
        self.closeOperation = close
    }

    deinit {
        assert(
            state.withLock { $0.closed },
            "ScreenStream leaked without an explicit close(): \(streamID)"
        )
    }

    public func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        guard !state.withLock({ $0.closed }) else { return nil }
        return try await nextOperation()
    }

    public func requestKeyframe() {
        guard !state.withLock({ $0.closed }) else { return }
        keyframeOperation()
    }

    public func close() async {
        let shouldClose = state.withLock { state in
            guard !state.closed else { return false }
            state.closed = true
            return true
        }
        guard shouldClose else { return }
        await closeOperation()
    }
}
