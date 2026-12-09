import Foundation
import TrailLogging
import TrailTools

typealias NetworkProxyEventOffer = @Sendable (NetworkProxyObservation) -> Void
typealias NetworkProxyDroppedEventSink = @Sendable (Int) async -> Void

/// One bounded, ordered bridge from NIO event loops into the async traffic broker.
final class NetworkProxyEventPump: @unchecked Sendable {
    private let queue: NetworkProxyEventQueue
    private let task: Task<Void, Never>

    init(
        maximumEvents: Int = 256,
        maximumBytes: Int = 16 * 1_024 * 1_024,
        logger: TrailLogger,
        artifactStore: NetworkTrafficArtifactStore? = nil,
        eventSink: @escaping NetworkProxyEventSink,
        droppedSink: @escaping NetworkProxyDroppedEventSink
    ) {
        precondition(maximumEvents > 0 && maximumBytes > 0)
        let queue = NetworkProxyEventQueue(
            maximumEvents: maximumEvents,
            maximumBytes: maximumBytes,
            logger: logger
        )
        task = Task {
            while let delivery = await queue.next() {
                switch delivery {
                case let .event(observation):
                    let event: NetworkEvent
                    if let artifactStore {
                        do {
                            event = try await artifactStore.persist(observation)
                        } catch {
                            logger.debug(
                                "Network traffic artifact persistence failed",
                                [
                                    "traffic": .id(artifactStore.trafficID),
                                    "flow": .id(observation.event.flowID),
                                    "error.type": .type(of: error),
                                ]
                            )
                            await droppedSink(1)
                            event = observation.event
                        }
                    } else {
                        event = observation.event
                    }
                    await eventSink(event)
                case let .dropped(count): await droppedSink(count)
                }
            }
        }
        self.queue = queue
    }

    func offer(_ event: NetworkEvent) {
        queue.offer(NetworkProxyObservation(event: event))
    }

    func offer(_ observation: NetworkProxyObservation) {
        queue.offer(observation)
    }

    func finish() async {
        queue.finish()
        await task.value
    }
}

private final class NetworkProxyEventQueue: @unchecked Sendable {
    fileprivate enum Delivery: Sendable {
        case event(NetworkProxyObservation)
        case dropped(Int)
    }

    private struct Buffered: Sendable {
        let observation: NetworkProxyObservation
        let byteCount: Int
    }

    private struct State {
        var buffered: [Buffered] = []
        var bufferedBytes = 0
        var droppedCount = 0
        var waiter: CheckedContinuation<Delivery?, Never>?
        var finishing = false
    }

    private let maximumEvents: Int
    private let maximumBytes: Int
    private let logger: TrailLogger
    private let lock = NSLock()
    private var state = State()

    init(maximumEvents: Int, maximumBytes: Int, logger: TrailLogger) {
        self.maximumEvents = maximumEvents
        self.maximumBytes = maximumBytes
        self.logger = logger
    }

    func offer(_ observation: NetworkProxyObservation) {
        let byteCount: Int
        do {
            let eventByteCount = try JSONEncoder().encode(observation.event).count
            let bodyByteCount = observation.capturedBody?.data.count ?? 0
            let (measuredByteCount, overflowed) = eventByteCount.addingReportingOverflow(bodyByteCount)
            byteCount = overflowed ? Int.max : measuredByteCount
        } catch {
            logger.debug(
                "Network proxy event size could not be measured",
                ["error.type": .type(of: error)]
            )
            recordDroppedEvent()
            return
        }

        let delivery = lock.withLock {
            () -> (CheckedContinuation<Delivery?, Never>, Delivery)? in
            guard !state.finishing else { return nil }
            if let waiter = state.waiter, state.buffered.isEmpty, state.droppedCount == 0 {
                state.waiter = nil
                return (waiter, .event(observation))
            }
            guard byteCount <= maximumBytes else {
                state.droppedCount = state.droppedCount == Int.max
                    ? Int.max
                    : state.droppedCount + 1
                return takeReadyWaiter()
            }
            while state.buffered.count >= maximumEvents
                || state.bufferedBytes + byteCount > maximumBytes
            {
                guard !state.buffered.isEmpty else {
                    state.droppedCount = state.droppedCount == Int.max
                        ? Int.max
                        : state.droppedCount + 1
                    return takeReadyWaiter()
                }
                let removed = state.buffered.removeFirst()
                state.bufferedBytes -= removed.byteCount
                state.droppedCount = state.droppedCount == Int.max
                    ? Int.max
                    : state.droppedCount + 1
            }
            state.buffered.append(Buffered(observation: observation, byteCount: byteCount))
            state.bufferedBytes += byteCount
            return takeReadyWaiter()
        }
        if let delivery { delivery.0.resume(returning: delivery.1) }
    }

    func next() async -> Delivery? {
        await withCheckedContinuation { continuation in
            let immediate = lock.withLock { () -> Delivery?? in
                if state.droppedCount > 0 {
                    let count = state.droppedCount
                    state.droppedCount = 0
                    return .some(.dropped(count))
                }
                if !state.buffered.isEmpty {
                    let first = state.buffered.removeFirst()
                    state.bufferedBytes -= first.byteCount
                    return .some(.event(first.observation))
                }
                if state.finishing { return .some(nil) }
                precondition(state.waiter == nil, "Only one Network proxy event drain is allowed.")
                state.waiter = continuation
                return nil
            }
            if let immediate { continuation.resume(returning: immediate) }
        }
    }

    func finish() {
        let delivery = lock.withLock {
            () -> (CheckedContinuation<Delivery?, Never>, Delivery?)? in
            guard !state.finishing else { return nil }
            state.finishing = true
            guard let waiter = state.waiter else { return nil }
            state.waiter = nil
            if state.droppedCount > 0 {
                let count = state.droppedCount
                state.droppedCount = 0
                return (waiter, .dropped(count))
            }
            if !state.buffered.isEmpty {
                let first = state.buffered.removeFirst()
                state.bufferedBytes -= first.byteCount
                return (waiter, .event(first.observation))
            }
            return (waiter, nil)
        }
        if let delivery { delivery.0.resume(returning: delivery.1) }
    }

    private func takeReadyWaiter() -> (CheckedContinuation<Delivery?, Never>, Delivery)? {
        guard let waiter = state.waiter else { return nil }
        if state.droppedCount > 0 {
            state.waiter = nil
            let count = state.droppedCount
            state.droppedCount = 0
            return (waiter, .dropped(count))
        }
        guard !state.buffered.isEmpty else { return nil }
        state.waiter = nil
        let first = state.buffered.removeFirst()
        state.bufferedBytes -= first.byteCount
        return (waiter, .event(first.observation))
    }

    private func recordDroppedEvent() {
        let delivery = lock.withLock {
            () -> (CheckedContinuation<Delivery?, Never>, Delivery)? in
            guard !state.finishing else { return nil }
            state.droppedCount = state.droppedCount == Int.max
                ? Int.max
                : state.droppedCount + 1
            return takeReadyWaiter()
        }
        if let delivery { delivery.0.resume(returning: delivery.1) }
    }
}
