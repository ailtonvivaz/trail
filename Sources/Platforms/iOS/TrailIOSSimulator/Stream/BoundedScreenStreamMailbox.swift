import Foundation
import Synchronization
import TrailRuntime

/// A single-subscriber mailbox for the encoded screen hot path.
///
/// Producers never suspend: `offer`, `requestKeyframe`, and `cancel` only hold a short mutex.
/// Backpressure discards stale encoded work and requires a fresh decoder synchronization point.
final class BoundedScreenStreamMailbox: PlatformScreenStreamSubscription, Sendable {
    private typealias Waiter = CheckedContinuation<
        Result<ScreenStreamEvent?, ScreenStreamTerminal>, Never
    >

    struct MetricsDiagnostics: Sendable {
        let statistics: ScreenStreamSubscriberStatistics
        let maximumBufferedChunkCount: UInt64
        let maximumBufferedByteCount: UInt64
    }

    private struct QueuedEvent {
        let event: ScreenStreamEvent
        let queuedAtMonotonicNanoseconds: UInt64
    }

    private struct State {
        var events: [QueuedEvent]
        var queuedPayloadBytes = 0
        var waiter: Waiter?
        var cachedConfiguration: EncodedScreenChunk?
        var awaitingKeyframe = false
        /// The companion panel's sequence: its own configuration and keyframe gate. Companion
        /// chunks are best effort; losing one never resynchronizes the main sequence.
        var companionConfiguration: EncodedScreenChunk?
        var companionAwaitingKeyframe = true
        var cancelled = false
        var terminal: ScreenStreamTerminal?
        let createdAtMonotonicNanoseconds: UInt64
        var firstSynchronizationPointRecorded = false
        var droppedFrameCount: UInt64 = 0
        var resynchronizationCount: UInt64 = 0
        var maximumBufferedChunkCount: UInt64 = 0
        var maximumBufferedByteCount: UInt64 = 0
        var queueNanoseconds = ScreenStreamDurationHistogramAccumulator()
        var firstSynchronizationPointNanoseconds = ScreenStreamDurationHistogramAccumulator()

        init(
            cachedConfiguration: EncodedScreenChunk?,
            createdAtMonotonicNanoseconds: UInt64
        ) {
            var events: [QueuedEvent] = []
            events.reserveCapacity(ScreenStreamLimits.maximumMailboxChunks)
            self.events = events
            self.cachedConfiguration = cachedConfiguration
            self.createdAtMonotonicNanoseconds = createdAtMonotonicNanoseconds
        }
    }

    private struct Effects {
        var delivery: (Waiter, Result<ScreenStreamEvent?, ScreenStreamTerminal>)?
        var requestKeyframe = false
        var requestCompanionKeyframe = false
    }

    private let state: Mutex<State>
    private let onKeyframeRequest: @Sendable () -> Void
    private let onCompanionKeyframeRequest: @Sendable () -> Void
    private let clock: any RuntimeClock

    init(
        cachedConfiguration: EncodedScreenChunk? = nil,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        onKeyframeRequest: @escaping @Sendable () -> Void,
        onCompanionKeyframeRequest: @escaping @Sendable () -> Void = {}
    ) {
        precondition(
            cachedConfiguration == nil || cachedConfiguration?.kind == .configuration,
            "The cached screen stream chunk must be codec configuration."
        )
        state = Mutex(State(
            cachedConfiguration: cachedConfiguration,
            createdAtMonotonicNanoseconds: clock.now()
        ))
        self.clock = clock
        self.onKeyframeRequest = onKeyframeRequest
        self.onCompanionKeyframeRequest = onCompanionKeyframeRequest
    }

    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        let now = clock.now()
        let result: Result<ScreenStreamEvent?, ScreenStreamTerminal> = await withCheckedContinuation {
            continuation in
            let immediate = state.withLock {
                state -> Result<ScreenStreamEvent?, ScreenStreamTerminal>? in
                if state.cancelled {
                    return state.terminal.map(Result.failure) ?? .success(nil)
                }
                if let event = Self.popFirst(from: &state, now: now) {
                    return .success(event)
                }
                guard state.waiter == nil else {
                    return .failure(.subscriberFailure(TrailError(
                        code: .claimConflict,
                        message: "A screen stream subscription supports only one pending next call."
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
        let now = clock.now()
        let effects = state.withLock { state -> Effects in
            guard !state.cancelled else { return Effects() }

            switch event {
            case let .chunk(chunk):
                switch chunk.kind {
                case .configuration:
                    state.cachedConfiguration = chunk
                    return Self.beginResynchronization(state: &state)

                case .keyframe:
                    return Self.offerKeyframe(chunk, state: &state, now: now)

                case .delta:
                    guard !state.awaitingKeyframe else {
                        state.droppedFrameCount = ScreenStreamSaturating.increment(
                            state.droppedFrameCount
                        )
                        return Effects()
                    }
                    return Self.offerOrdinary(event, state: &state, now: now)
                }

            case .statistics:
                return Self.offerStatistics(event, state: &state, now: now)

            case let .companion(chunk):
                return Self.offerCompanion(chunk, state: &state, now: now)
            }
        }
        apply(effects)
    }

    func requestKeyframe() {
        let effects = state.withLock { state -> Effects in
            guard !state.cancelled else { return Effects() }
            // Already waiting (for example, after a geometry change that expects the producer's
            // next IDR): a static screen produces no next frame, so the subscriber's explicit
            // request still reaches the producer, which coalesces captures.
            guard !state.awaitingKeyframe else { return Effects(requestKeyframe: true) }
            return Self.beginResynchronization(state: &state)
        }
        apply(effects)
    }

    /// Drops stale decoder work when the producer already has a forced IDR in hand (for example,
    /// the first frame of a new resolution epoch). Unlike `requestKeyframe`, this does not ask the
    /// shared source for another capture.
    func awaitNextSynchronizationPoint() {
        state.withLock { state in
            guard !state.cancelled else { return }
            _ = Self.beginResynchronization(state: &state)
        }
    }

    /// Publishes the codec configuration and its paired IDR atomically, avoiding a redundant
    /// keyframe request between the two chunks.
    func offerSynchronizationPoint(
        configuration: EncodedScreenChunk,
        keyframe: EncodedScreenChunk
    ) {
        precondition(configuration.kind == .configuration)
        precondition(keyframe.kind == .keyframe)
        let now = clock.now()
        let effects = state.withLock { state -> Effects in
            guard !state.cancelled else { return Effects() }
            return Self.offerSynchronizationPoint(
                configuration: configuration,
                keyframe: keyframe,
                state: &state,
                now: now
            )
        }
        // The pair's own keyframe is in hand: only a dropped companion asks for another.
        Self.resume(effects.delivery)
        if effects.requestCompanionKeyframe { onCompanionKeyframeRequest() }
    }

    private func apply(_ effects: Effects) {
        Self.resume(effects.delivery)
        if effects.requestKeyframe { onKeyframeRequest() }
        if effects.requestCompanionKeyframe { onCompanionKeyframeRequest() }
    }

    func statisticsSnapshot() -> ScreenStreamSubscriberStatistics {
        metricsDiagnostics().statistics
    }

    func metricsDiagnostics() -> MetricsDiagnostics {
        state.withLock { state in
            MetricsDiagnostics(
                statistics: ScreenStreamSubscriberStatistics(
                    droppedFrameCount: state.droppedFrameCount,
                    resynchronizationCount: state.resynchronizationCount,
                    bufferedChunkCount: UInt64(clamping: state.events.count),
                    bufferedByteCount: UInt64(clamping: state.queuedPayloadBytes),
                    awaitingKeyframeCount: state.awaitingKeyframe ? 1 : 0,
                    queueNanoseconds: state.queueNanoseconds.snapshot,
                    firstSynchronizationPointNanoseconds:
                        state.firstSynchronizationPointNanoseconds.snapshot
                ),
                maximumBufferedChunkCount: state.maximumBufferedChunkCount,
                maximumBufferedByteCount: state.maximumBufferedByteCount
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
            state.queuedPayloadBytes = 0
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
        state: inout State,
        now: UInt64
    ) -> Effects {
        guard state.cachedConfiguration?.epoch == keyframe.epoch else {
            return terminate(
                state: &state,
                terminal: .subscriberFailure(TrailError(
                    code: .hostTransportUnavailable,
                    message: "An H.264 keyframe arrived without decoder configuration for its epoch."
                ))
            )
        }
        let event = ScreenStreamEvent.chunk(keyframe)
        if !state.awaitingKeyframe {
            if let waiter = state.waiter {
                state.waiter = nil
                recordFirstSynchronizationPointIfNeeded(state: &state, now: now)
                return Effects(delivery: (waiter, .success(event)))
            }
            if canAppend([event], to: state) {
                append(event, to: &state, queuedAt: now)
                recordFirstSynchronizationPointIfNeeded(state: &state, now: now)
                return Effects()
            }
            _ = beginResynchronization(state: &state)
        } else {
            clearQueuedEvents(state: &state, recordDrops: true)
        }

        let configuration = state.cachedConfiguration.flatMap {
            $0.epoch == keyframe.epoch ? ScreenStreamEvent.chunk($0) : nil
        }
        var synchronizationPoint = configuration.map { [$0] } ?? []
        synchronizationPoint.append(event)

        var effects = Effects()
        if let waiter = state.waiter {
            let remainder = Array(synchronizationPoint.dropFirst())
            guard Self.canAppend(remainder, to: state) else {
                return terminate(
                    state: &state,
                    terminal: .subscriberFailure(
                        synchronizationPointOverflowError(events: synchronizationPoint)
                    )
                )
            }
            state.waiter = nil
            effects.delivery = (waiter, .success(synchronizationPoint[0]))
            synchronizationPoint = remainder
        } else {
            guard Self.canAppend(synchronizationPoint, to: state) else {
                return terminate(
                    state: &state,
                    terminal: .subscriberFailure(
                        synchronizationPointOverflowError(events: synchronizationPoint)
                    )
                )
            }
        }

        for event in synchronizationPoint {
            Self.append(event, to: &state, queuedAt: now)
        }
        state.awaitingKeyframe = false
        recordFirstSynchronizationPointIfNeeded(state: &state, now: now)
        return effects
    }

    /// Every subscriber receives both sequence-bearing chunks. Sending only the IDR to an
    /// already-synchronized subscriber would create an apparent wire gap because the shared
    /// producer has already assigned a sequence to the configuration chunk.
    private static func offerSynchronizationPoint(
        configuration: EncodedScreenChunk,
        keyframe: EncodedScreenChunk,
        state: inout State,
        now: UInt64
    ) -> Effects {
        state.cachedConfiguration = configuration
        var synchronizationPoint = [
            ScreenStreamEvent.chunk(configuration),
            ScreenStreamEvent.chunk(keyframe),
        ]

        if state.awaitingKeyframe {
            clearQueuedEvents(state: &state, recordDrops: true)
        } else if state.waiter == nil, !canAppend(synchronizationPoint, to: state) {
            _ = beginResynchronization(state: &state)
        }

        var effects = Effects()
        if let waiter = state.waiter {
            let remainder = Array(synchronizationPoint.dropFirst())
            guard canAppend(remainder, to: state) else {
                return terminate(
                    state: &state,
                    terminal: .subscriberFailure(
                        synchronizationPointOverflowError(events: synchronizationPoint)
                    )
                )
            }
            state.waiter = nil
            effects.delivery = (waiter, .success(synchronizationPoint[0]))
            synchronizationPoint = remainder
        } else {
            guard canAppend(synchronizationPoint, to: state) else {
                return terminate(
                    state: &state,
                    terminal: .subscriberFailure(
                        synchronizationPointOverflowError(events: synchronizationPoint)
                    )
                )
            }
        }

        for event in synchronizationPoint {
            append(event, to: &state, queuedAt: now)
        }
        state.awaitingKeyframe = false
        recordFirstSynchronizationPointIfNeeded(state: &state, now: now)
        return effects
    }

    private static func offerOrdinary(
        _ event: ScreenStreamEvent,
        state: inout State,
        now: UInt64
    ) -> Effects {
        if let waiter = state.waiter {
            state.waiter = nil
            return Effects(delivery: (waiter, .success(event)))
        }
        guard canAppend([event], to: state) else {
            return beginResynchronization(
                state: &state,
                additionallyDroppedFrameCount: droppedFrameCount(in: event)
            )
        }
        append(event, to: &state, queuedAt: now)
        return Effects()
    }

    /// A companion configuration waits for its keyframe; the pair goes out together, and deltas
    /// only after it. Without room the companion waits for its next keyframe; the main sequence
    /// is never touched.
    private static func offerCompanion(
        _ chunk: EncodedScreenChunk,
        state: inout State,
        now: UInt64
    ) -> Effects {
        switch chunk.kind {
        case .configuration:
            state.companionConfiguration = chunk
            state.companionAwaitingKeyframe = true
            return Effects()
        case .keyframe:
            guard let configuration = state.companionConfiguration else {
                return Effects(requestCompanionKeyframe: true)
            }
            var events: [ScreenStreamEvent] = [.companion(configuration), .companion(chunk)]
            var delivery: (Waiter, Result<ScreenStreamEvent?, ScreenStreamTerminal>)?
            if let waiter = state.waiter {
                state.waiter = nil
                delivery = (waiter, .success(events.removeFirst()))
            }
            guard canAppend(events, to: state) else {
                state.companionAwaitingKeyframe = true
                return Effects(delivery: delivery, requestCompanionKeyframe: true)
            }
            for event in events { append(event, to: &state, queuedAt: now) }
            state.companionAwaitingKeyframe = false
            return Effects(delivery: delivery)
        case .delta:
            guard !state.companionAwaitingKeyframe else { return Effects() }
            let event = ScreenStreamEvent.companion(chunk)
            if let waiter = state.waiter {
                state.waiter = nil
                return Effects(delivery: (waiter, .success(event)))
            }
            guard canAppend([event], to: state) else {
                state.companionAwaitingKeyframe = true
                return Effects(requestCompanionKeyframe: true)
            }
            append(event, to: &state, queuedAt: now)
            return Effects()
        }
    }

    private static func offerStatistics(
        _ event: ScreenStreamEvent,
        state: inout State,
        now: UInt64
    ) -> Effects {
        if let waiter = state.waiter {
            state.waiter = nil
            return Effects(delivery: (waiter, .success(event)))
        }
        if let index = state.events.lastIndex(where: {
            if case .statistics = $0.event { return true }
            return false
        }) {
            state.events[index] = QueuedEvent(
                event: event,
                queuedAtMonotonicNanoseconds: now
            )
            return Effects()
        }
        guard canAppend([event], to: state) else {
            return Effects()
        }
        append(event, to: &state, queuedAt: now)
        return Effects()
    }

    private static func beginResynchronization(
        state: inout State,
        additionallyDroppedFrameCount: UInt64 = 0
    ) -> Effects {
        let dropped = ScreenStreamSaturating.add(
            droppedFrameCount(in: state.events),
            additionallyDroppedFrameCount
        )
        state.droppedFrameCount = ScreenStreamSaturating.add(state.droppedFrameCount, dropped)
        let droppedCompanion = state.events.contains {
            if case .companion = $0.event { return true }
            return false
        }
        clearQueuedEvents(state: &state, recordDrops: false)
        if droppedCompanion { state.companionAwaitingKeyframe = true }
        guard !state.awaitingKeyframe else {
            return Effects(requestCompanionKeyframe: droppedCompanion)
        }
        state.awaitingKeyframe = true
        if state.firstSynchronizationPointRecorded {
            state.resynchronizationCount = ScreenStreamSaturating.increment(
                state.resynchronizationCount
            )
        }
        return Effects(requestKeyframe: true, requestCompanionKeyframe: droppedCompanion)
    }

    private static func terminate(
        state: inout State,
        terminal: ScreenStreamTerminal
    ) -> Effects {
        guard !state.cancelled else { return Effects() }
        state.cancelled = true
        state.terminal = terminal
        state.events.removeAll(keepingCapacity: false)
        state.queuedPayloadBytes = 0
        state.awaitingKeyframe = false
        state.cachedConfiguration = nil
        defer { state.waiter = nil }
        guard let waiter = state.waiter else { return Effects() }
        return Effects(delivery: (waiter, .failure(terminal)))
    }

    private static func synchronizationPointOverflowError(
        events: [ScreenStreamEvent]
    ) -> TrailError {
        let bytes = events.reduce(into: 0) { count, event in
            if case let .chunk(chunk) = event { count += chunk.payload.count }
        }
        return TrailError(
            code: .hostTransportUnavailable,
            message: "An H.264 decoder synchronization point exceeds the bounded subscriber mailbox.",
            details: [
                .init(key: "bytes", value: String(bytes)),
                .init(
                    key: "maximumBytes",
                    value: String(ScreenStreamLimits.maximumMailboxBytes)
                ),
            ]
        )
    }

    private static func canAppend(_ events: [ScreenStreamEvent], to state: State) -> Bool {
        guard state.events.count + events.count <= ScreenStreamLimits.maximumMailboxChunks else {
            return false
        }
        let addedBytes = events.reduce(into: 0) { count, event in
            count += payloadBytes(of: event)
        }
        let sum = state.queuedPayloadBytes.addingReportingOverflow(addedBytes)
        return !sum.overflow && sum.partialValue <= ScreenStreamLimits.maximumMailboxBytes
    }

    private static func append(
        _ event: ScreenStreamEvent,
        to state: inout State,
        queuedAt: UInt64
    ) {
        state.events.append(QueuedEvent(
            event: event,
            queuedAtMonotonicNanoseconds: queuedAt
        ))
        state.queuedPayloadBytes += payloadBytes(of: event)
        state.maximumBufferedChunkCount = max(
            state.maximumBufferedChunkCount,
            UInt64(clamping: state.events.count)
        )
        state.maximumBufferedByteCount = max(
            state.maximumBufferedByteCount,
            UInt64(clamping: state.queuedPayloadBytes)
        )
        assert(state.events.count <= ScreenStreamLimits.maximumMailboxChunks)
        assert(state.queuedPayloadBytes <= ScreenStreamLimits.maximumMailboxBytes)
    }

    private static func popFirst(from state: inout State, now: UInt64) -> ScreenStreamEvent? {
        guard !state.events.isEmpty else { return nil }
        let queued = state.events.removeFirst()
        state.queuedPayloadBytes -= payloadBytes(of: queued.event)
        if now >= queued.queuedAtMonotonicNanoseconds {
            state.queueNanoseconds.record(now - queued.queuedAtMonotonicNanoseconds)
        }
        return queued.event
    }

    private static func clearQueuedEvents(state: inout State, recordDrops: Bool) {
        if recordDrops {
            state.droppedFrameCount = ScreenStreamSaturating.add(
                state.droppedFrameCount,
                droppedFrameCount(in: state.events)
            )
        }
        state.events.removeAll(keepingCapacity: true)
        state.queuedPayloadBytes = 0
    }

    private static func payloadBytes(of event: ScreenStreamEvent) -> Int {
        switch event {
        case let .chunk(chunk), let .companion(chunk): chunk.payload.count
        case .statistics: 0
        }
    }

    private static func droppedFrameCount(in events: [QueuedEvent]) -> UInt64 {
        events.reduce(into: UInt64(0)) { count, queued in
            count = ScreenStreamSaturating.add(count, droppedFrameCount(in: queued.event))
        }
    }

    private static func droppedFrameCount(in event: ScreenStreamEvent) -> UInt64 {
        guard case let .chunk(chunk) = event, chunk.kind != .configuration else { return 0 }
        return 1
    }

    private static func recordFirstSynchronizationPointIfNeeded(
        state: inout State,
        now: UInt64
    ) {
        guard !state.firstSynchronizationPointRecorded else { return }
        state.firstSynchronizationPointRecorded = true
        guard now >= state.createdAtMonotonicNanoseconds else { return }
        state.firstSynchronizationPointNanoseconds.record(
            now - state.createdAtMonotonicNanoseconds
        )
    }

    private static func resume(
        _ delivery: (Waiter, Result<ScreenStreamEvent?, ScreenStreamTerminal>)?
    ) {
        guard let delivery else { return }
        delivery.0.resume(returning: delivery.1)
    }
}
