// TODO(physical-device): extract with the Android hub (a copy of AndroidBoundedScreenStreamMailbox).
import Foundation
import TrailLogging
import Synchronization
import TrailRuntime

/// Per-subscriber non-suspending mailbox for the physical iPhone encoded stream hot path.
final class IOSDeviceBoundedScreenStreamMailbox: PlatformScreenStreamSubscription, Sendable {
    private typealias Waiter = CheckedContinuation<
        Result<ScreenStreamEvent?, ScreenStreamTerminal>, Never
    >

    private struct QueuedEvent {
        let event: ScreenStreamEvent
        let payloadBytes: Int
    }

    private struct State {
        var events: [QueuedEvent] = []
        var payloadBytes = 0
        var waiter: Waiter?
        var cachedConfiguration: EncodedScreenChunk?
        var awaitingKeyframe = false
        /// A configuration has left and its paired keyframe heads the queue: the consumer reads
        /// the two as one synchronization point, so no resynchronization may drop that keyframe.
        var owesKeyframe = false
        var cancelled = false
        var terminal: ScreenStreamTerminal?
        var droppedFrameCount: UInt64 = 0
        var resynchronizationCount: UInt64 = 0

        let maximumChunks: Int
        let maximumBytes: Int

        init(
            cachedConfiguration: EncodedScreenChunk?,
            maximumChunks: Int,
            maximumBytes: Int
        ) {
            self.maximumChunks = maximumChunks
            self.maximumBytes = maximumBytes
            events.reserveCapacity(min(maximumChunks, 64))
            self.cachedConfiguration = cachedConfiguration
        }
    }

    private struct Effects {
        var delivery: (Waiter, Result<ScreenStreamEvent?, ScreenStreamTerminal>)?
        var requestKeyframe = false
    }

    private let state: Mutex<State>
    private let onKeyframeRequest: @Sendable () -> Void

    init(
        cachedConfiguration: EncodedScreenChunk? = nil,
        maximumChunks: Int = ScreenStreamLimits.maximumMailboxChunks,
        maximumBytes: Int = ScreenStreamLimits.maximumMailboxBytes,
        onKeyframeRequest: @escaping @Sendable () -> Void
    ) {
        precondition(
            cachedConfiguration == nil || cachedConfiguration?.kind == .configuration,
            "The cached iOS device screen stream chunk must be codec configuration."
        )
        state = Mutex(State(
            cachedConfiguration: cachedConfiguration,
            maximumChunks: maximumChunks,
            maximumBytes: maximumBytes
        ))
        self.onKeyframeRequest = onKeyframeRequest
    }

    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        let result: Result<ScreenStreamEvent?, ScreenStreamTerminal> = await withCheckedContinuation {
            continuation in
            let immediate = state.withLock {
                state -> Result<ScreenStreamEvent?, ScreenStreamTerminal>? in
                if state.cancelled {
                    return state.terminal.map(Result.failure) ?? .success(nil)
                }
                if let first = state.events.first {
                    state.events.removeFirst()
                    state.payloadBytes -= first.payloadBytes
                    Self.noteDelivered(first.event, state: &state)
                    return .success(first.event)
                }
                guard state.waiter == nil else {
                    return .failure(.subscriberFailure(TrailError(
                        code: .claimConflict,
                        message: "An iOS device screen stream subscription supports one pending next call."
                    )))
                }
                state.waiter = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
        return try result.get()
    }

    func offer(_ event: ScreenStreamEvent) {
        let effects = state.withLock { state -> Effects in
            guard !state.cancelled else { return Effects() }
            switch event {
            case let .chunk(chunk):
                switch chunk.kind {
                case .configuration:
                    state.cachedConfiguration = chunk
                    return Self.beginResynchronization(state: &state, requestsProducer: true)
                case .keyframe:
                    return Self.offerKeyframe(chunk, state: &state)
                case .delta:
                    guard !state.awaitingKeyframe else {
                        state.droppedFrameCount = Self.increment(state.droppedFrameCount)
                        return Effects()
                    }
                    return Self.offerOrdinary(event, state: &state)
                }
            case .statistics:
                return Self.offerStatistics(event, state: &state)
            case .companion:
                // A physical iPhone has one display; no producer offers a companion panel.
                return Effects()
            }
        }
        Self.resume(effects.delivery)
        if effects.requestKeyframe { onKeyframeRequest() }
    }

    func requestKeyframe() {
        let effects = state.withLock { state -> Effects in
            guard !state.cancelled, !state.awaitingKeyframe else { return Effects() }
            return Self.beginResynchronization(state: &state, requestsProducer: true)
        }
        Self.resume(effects.delivery)
        if effects.requestKeyframe { onKeyframeRequest() }
    }

    /// Discards decoder state for a producer-known epoch transition without requesting once per
    /// subscriber. The hub follows this with one coalesced producer keyframe request.
    func awaitNextSynchronizationPoint() {
        state.withLock { state in
            guard !state.cancelled else { return }
            _ = Self.beginResynchronization(state: &state, requestsProducer: false)
        }
    }

    /// Publishes configuration and its paired IDR as one bounded synchronization point without
    /// requesting another producer keyframe between the two sequence-bearing chunks.
    func offerSynchronizationPoint(
        configuration: EncodedScreenChunk,
        keyframe: EncodedScreenChunk
    ) {
        precondition(configuration.kind == .configuration)
        precondition(keyframe.kind == .keyframe)
        let effects = state.withLock { state -> Effects in
            guard !state.cancelled else { return Effects() }
            return Self.offerSynchronizationPoint(
                configuration: configuration,
                keyframe: keyframe,
                state: &state
            )
        }
        Self.resume(effects.delivery)
    }

    /// Whether this mailbox was offered the configuration of `epoch` (with its keyframe) and is not waiting
    /// for a resynchronization: a keyframe request would only discard what it holds.
    func hasSynchronizationPoint(epoch: ScreenStreamEpoch) -> Bool {
        state.withLock { state in
            !state.cancelled && !state.awaitingKeyframe && state.cachedConfiguration?.epoch == epoch
        }
    }

    /// Whether this subscriber dropped its decoder state and waits for the next configuration + keyframe.
    var isAwaitingKeyframe: Bool {
        state.withLock { !$0.cancelled && $0.awaitingKeyframe }
    }

    func statisticsSnapshot() -> ScreenStreamSubscriberStatistics {
        state.withLock { state in
            ScreenStreamSubscriberStatistics(
                droppedFrameCount: state.droppedFrameCount,
                resynchronizationCount: state.resynchronizationCount,
                bufferedChunkCount: UInt64(clamping: state.events.count),
                bufferedByteCount: UInt64(clamping: state.payloadBytes),
                awaitingKeyframeCount: state.awaitingKeyframe ? 1 : 0
            )
        }
    }

    func cancel() {
        finish(throwing: nil)
    }

    func finish(throwing terminal: ScreenStreamTerminal) {
        finish(throwing: Optional(terminal))
    }

    private func finish(throwing terminal: ScreenStreamTerminal?) {
        let completion = state.withLock { state -> (Waiter?, ScreenStreamTerminal?)? in
            guard !state.cancelled else { return nil }
            state.cancelled = true
            state.terminal = terminal
            state.events.removeAll(keepingCapacity: false)
            state.payloadBytes = 0
            state.awaitingKeyframe = false
            state.cachedConfiguration = nil
            defer { state.waiter = nil }
            return (state.waiter, terminal)
        }
        guard let completion, let waiter = completion.0 else { return }
        waiter.resume(returning: completion.1.map(Result.failure) ?? .success(nil))
    }

    private static func offerKeyframe(
        _ keyframe: EncodedScreenChunk,
        state: inout State
    ) -> Effects {
        guard let configuration = state.cachedConfiguration,
              configuration.epoch == keyframe.epoch
        else {
            return terminate(
                state: &state,
                terminal: .subscriberFailure(TrailError(
                    code: .hostTransportUnavailable,
                    message: "An iOS device HEVC keyframe arrived without configuration for its epoch."
                ))
            )
        }

        if state.awaitingKeyframe {
            clearQueuedEvents(state: &state, recordDrops: true)
            let events: [ScreenStreamEvent] = [.chunk(configuration), .chunk(keyframe)]
            guard canAppend(events, to: state) else {
                return terminate(
                    state: &state,
                    terminal: .subscriberFailure(TrailError(
                        code: .hostTransportUnavailable,
                        message: "The iOS device decoder synchronization point exceeds mailbox bounds."
                    ))
                )
            }
            state.awaitingKeyframe = false
            state.resynchronizationCount = increment(state.resynchronizationCount)
            return enqueue(events, state: &state)
        }

        return offerOrdinary(.chunk(keyframe), state: &state)
    }

    private static func offerSynchronizationPoint(
        configuration: EncodedScreenChunk,
        keyframe: EncodedScreenChunk,
        state: inout State
    ) -> Effects {
        state.cachedConfiguration = configuration
        var events: [ScreenStreamEvent] = [
            .chunk(configuration),
            .chunk(keyframe),
        ]
        if state.awaitingKeyframe {
            clearQueuedEvents(state: &state, recordDrops: true)
        } else if state.waiter == nil, !canAppend(events, to: state) {
            _ = beginResynchronization(state: &state, requestsProducer: false)
        }
        let completesResynchronization = state.awaitingKeyframe

        var effects = Effects()
        if let waiter = state.waiter {
            let remainder = Array(events.dropFirst())
            guard canAppend(remainder, to: state) else {
                return terminate(
                    state: &state,
                    terminal: .subscriberFailure(Self.synchronizationPointOverflowError(events))
                )
            }
            state.waiter = nil
            effects.delivery = (waiter, .success(events[0]))
            Self.noteDelivered(events[0], state: &state)
            events = remainder
        } else {
            guard canAppend(events, to: state) else {
                return terminate(
                    state: &state,
                    terminal: .subscriberFailure(Self.synchronizationPointOverflowError(events))
                )
            }
        }

        for event in events { append(event, to: &state) }
        state.awaitingKeyframe = false
        if completesResynchronization {
            state.resynchronizationCount = increment(state.resynchronizationCount)
        }
        return effects
    }

    private static func offerOrdinary(
        _ event: ScreenStreamEvent,
        state: inout State
    ) -> Effects {
        if let waiter = state.waiter {
            state.waiter = nil
            noteDelivered(event, state: &state)
            return Effects(delivery: (waiter, .success(event)))
        }
        guard canAppend([event], to: state) else {
            if case .chunk = event {
                state.droppedFrameCount = increment(state.droppedFrameCount)
            }
            return beginResynchronization(state: &state, requestsProducer: true)
        }
        append(event, to: &state)
        return Effects()
    }

    private static func offerStatistics(
        _ event: ScreenStreamEvent,
        state: inout State
    ) -> Effects {
        if let waiter = state.waiter, state.events.isEmpty {
            state.waiter = nil
            return Effects(delivery: (waiter, .success(event)))
        }
        if let index = state.events.lastIndex(where: {
            if case .statistics = $0.event { return true }
            return false
        }) {
            state.events[index] = QueuedEvent(event: event, payloadBytes: 0)
            return Effects()
        }
        guard canAppend([event], to: state) else { return Effects() }
        append(event, to: &state)
        return Effects()
    }

    private static func enqueue(
        _ events: [ScreenStreamEvent],
        state: inout State
    ) -> Effects {
        guard let waiter = state.waiter, let first = events.first else {
            for event in events { append(event, to: &state) }
            return Effects()
        }
        state.waiter = nil
        noteDelivered(first, state: &state)
        for event in events.dropFirst() { append(event, to: &state) }
        return Effects(delivery: (waiter, .success(first)))
    }

    private static func beginResynchronization(
        state: inout State,
        requestsProducer: Bool
    ) -> Effects {
        clearQueuedEvents(state: &state, recordDrops: true)
        guard !state.awaitingKeyframe else { return Effects() }
        state.awaitingKeyframe = true
        return Effects(requestKeyframe: requestsProducer)
    }

    private static func terminate(
        state: inout State,
        terminal: ScreenStreamTerminal
    ) -> Effects {
        // Why a subscription ended is invisible to the client (it only sees the socket close).
        TrailLogger(.ios, "device-mirror").debug(
            "device screen stream subscription terminated",
            [
                "disposition": .public(terminal.disposition),
                "error.code": .public(terminal.error.code),
                "error": .private(terminal.error.message),
            ]
        )
        state.cancelled = true
        state.terminal = terminal
        clearQueuedEvents(state: &state, recordDrops: false)
        state.awaitingKeyframe = false
        state.owesKeyframe = false
        state.cachedConfiguration = nil
        defer { state.waiter = nil }
        return Effects(delivery: state.waiter.map { ($0, .failure(terminal)) })
    }

    private static func synchronizationPointOverflowError(
        _ events: [ScreenStreamEvent]
    ) -> TrailError {
        let bytes = events.reduce(into: 0) { count, event in
            if case let .chunk(chunk) = event { count += chunk.payload.count }
        }
        return TrailError(
            code: .hostTransportUnavailable,
            message: "The iOS device decoder synchronization point exceeds mailbox bounds.",
            details: [
                .init(key: "bytes", value: String(bytes)),
                .init(
                    key: "maximumBytes",
                    value: String(ScreenStreamLimits.maximumMailboxBytes)
                ),
            ]
        )
    }

    /// Drops what is queued, but never the keyframe a delivered configuration is waiting for
    /// (`owesKeyframe`); a terminal clears everything.
    private static func clearQueuedEvents(state: inout State, recordDrops: Bool) {
        let kept: QueuedEvent? = if recordDrops, state.owesKeyframe, let first = state.events.first,
            case let .chunk(chunk) = first.event, chunk.kind == .keyframe { first } else { nil }
        if recordDrops {
            for queued in state.events.dropFirst(kept == nil ? 0 : 1) {
                if case .chunk = queued.event {
                    state.droppedFrameCount = increment(state.droppedFrameCount)
                }
            }
        }
        state.events.removeAll(keepingCapacity: true)
        state.payloadBytes = 0
        if let kept { append(kept.event, to: &state) }
    }

    /// Tracks whether the consumer now holds a configuration whose keyframe is still queued.
    private static func noteDelivered(_ event: ScreenStreamEvent, state: inout State) {
        guard case let .chunk(chunk) = event else { return }
        switch chunk.kind {
        case .configuration: state.owesKeyframe = true
        case .keyframe, .delta: state.owesKeyframe = false
        }
    }

    private static func canAppend(
        _ events: [ScreenStreamEvent],
        to state: State
    ) -> Bool {
        guard state.events.count + events.count <= state.maximumChunks else {
            return false
        }
        let additional = events.reduce(into: 0) { count, event in
            if case let .chunk(chunk) = event { count += chunk.payload.count }
        }
        return additional <= state.maximumBytes - state.payloadBytes
    }

    private static func append(_ event: ScreenStreamEvent, to state: inout State) {
        let bytes = if case let .chunk(chunk) = event { chunk.payload.count } else { 0 }
        state.events.append(QueuedEvent(event: event, payloadBytes: bytes))
        state.payloadBytes += bytes
    }

    private static func resume(
        _ delivery: (Waiter, Result<ScreenStreamEvent?, ScreenStreamTerminal>)?
    ) {
        delivery?.0.resume(returning: delivery!.1)
    }

    private static func increment(_ value: UInt64) -> UInt64 {
        value == .max ? .max : value + 1
    }
}
