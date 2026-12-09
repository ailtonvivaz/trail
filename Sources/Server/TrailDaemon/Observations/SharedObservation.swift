import Foundation
import Synchronization
import TrailRuntime

/// The state of one shared observation. Owned by `ObservationHub` and only touched on its actor.
final class SharedObservation {
    let key: ObservationKey
    let topicClass: ObservationTopicClass
    let epoch: String
    /// The hub's start number for this source; anything a stopped source reports carries an old one.
    let generation: UInt64
    private let ringCapacity: Int

    var feedTask: Task<Void, Never>?
    var lingerTask: Task<Void, Never>?
    /// Identifies the pending linger; a linger that fires after a newer one was armed (or after a
    /// subscriber came back) finds another token and does nothing.
    var lingerToken: UInt64?

    /// Subscribers that joined and have no mailbox yet (state: waiting for the first value).
    var attaching: Set<UInt64> = []
    var firstValueWaiters: [UInt64: CheckedContinuation<Void, any Error>] = [:]
    var mailboxes: [UInt64: ObservationMailbox] = [:]
    /// Set once the observation is over; a subscriber attaching late gets it at once.
    var terminal: ObservationMessage?

    // state
    /// The hub-wide revision of the current value: opaque, strictly increasing for this key and
    /// never reused by another source of the same key (see `ObservationHub.nextRevision()`).
    private(set) var revision: UInt64 = 0
    private(set) var body: Data?

    // flow
    private(set) var tip: UInt64 = 0
    private(set) var ring: [ObservationFlowEvent] = []

    init(
        key: ObservationKey,
        topicClass: ObservationTopicClass,
        epoch: String,
        generation: UInt64,
        ringCapacity: Int
    ) {
        self.key = key
        self.topicClass = topicClass
        self.epoch = epoch
        self.generation = generation
        self.ringCapacity = max(0, ringCapacity)
    }

    var subscriberCount: Int {
        attaching.count + mailboxes.count
    }

    /// Whether `value` is a change. Equal bytes are not: no revision, no message.
    func isNewState(_ value: Data) -> Bool {
        value != body
    }

    /// Takes a new state value under `revision`, which the hub draws from its own counter only
    /// for a value `isNewState(_:)` accepted.
    func acceptState(
        _ value: Data,
        revision: UInt64,
        observedAtMonotonicNanoseconds: UInt64
    ) -> ObservationMessage {
        self.revision = revision
        body = value
        return .state(
            revision: revision,
            observedAtMonotonicNanoseconds: observedAtMonotonicNanoseconds,
            body: value
        )
    }

    /// Numbers a new event (offsets start at 1) and keeps it in the replay ring.
    func acceptEvent(_ value: Data) -> ObservationFlowEvent {
        tip += 1
        let event = ObservationFlowEvent(offset: tip, body: value)
        if ringCapacity > 0 {
            ring.append(event)
            if ring.count > ringCapacity {
                ring.removeFirst(ring.count - ringCapacity)
            }
        }
        return event
    }

    func opening(resume: ObservationResume?) throws -> ObservationOpening {
        switch topicClass {
        case .state:
            guard let body else {
                throw TrailError(
                    code: .internal,
                    message: "The observation has no value to open with.",
                    details: [.init(key: "topic", value: key.topic)]
                )
            }
            if let resume, resume.epoch == epoch, resume.position == revision {
                return .unchanged(epoch: epoch, revision: revision)
            }
            return .value(epoch: epoch, revision: revision, body: body)
        case .flow:
            guard let resume else {
                return .position(epoch: epoch, offset: tip, replay: [], resync: false)
            }
            // The ring holds offsets oldest...tip; the subscriber needs everything after its own.
            let oldest = ring.first?.offset ?? (tip + 1)
            let covered = resume.epoch == epoch
                && resume.position <= tip
                && resume.position + 1 >= oldest
            guard covered else {
                return .position(epoch: epoch, offset: tip, replay: [], resync: true)
            }
            return .position(
                epoch: epoch,
                offset: resume.position,
                replay: ring.filter { $0.offset > resume.position },
                resync: false
            )
        }
    }
}

/// One subscriber's inbox. The hub only ever puts into it, under a lock and without waiting, so a
/// slow subscriber never holds the hub; the subscriber pulls from it through an `AsyncStream`.
///
/// `latest` (state) keeps only the newest pending message. `bounded` (flow) keeps up to its
/// capacity and counts what it had to refuse; the count goes out as `.dropped` right before the
/// next message it accepts (or before `.ended`). `.ended` is never refused and always last.
final class ObservationMailbox: Sendable {
    enum Policy: Sendable {
        case latest
        case bounded(Int)
    }

    private struct State: Sendable {
        var queue: [ObservationMessage] = []
        var pendingDropped = 0
        /// Ended, closed by the subscriber or cancelled: nothing more comes in.
        var closed = false
        var consumerCancelled = false
        var waiter: CheckedContinuation<ObservationMessage?, Never>?

        /// The parked consumer and the message it should get, when both exist.
        mutating func handOff() -> (CheckedContinuation<ObservationMessage?, Never>, ObservationMessage)? {
            guard let waiter, !queue.isEmpty else { return nil }
            self.waiter = nil
            return (waiter, queue.removeFirst())
        }
    }

    private let policy: Policy
    private let state = Mutex(State())
    private let onConsumerCancelled: @Sendable () -> Void

    init(policy: Policy, onConsumerCancelled: @escaping @Sendable () -> Void) {
        switch policy {
        case .latest:
            self.policy = .latest
        case .bounded(let capacity):
            self.policy = .bounded(max(1, capacity))
        }
        self.onConsumerCancelled = onConsumerCancelled
    }

    func makeStream() -> AsyncStream<ObservationMessage> {
        AsyncStream(unfolding: { await self.next() })
    }

    /// A state value or a flow event.
    func deliver(_ message: ObservationMessage) {
        let handOff = state.withLock { state -> (CheckedContinuation<ObservationMessage?, Never>, ObservationMessage)? in
            guard !state.closed else { return nil }
            switch policy {
            case .latest:
                state.queue = [message]
            case .bounded(let capacity):
                guard state.queue.count < capacity else {
                    state.pendingDropped += 1
                    return nil
                }
                if state.pendingDropped > 0 {
                    state.queue.append(.dropped(count: state.pendingDropped))
                    state.pendingDropped = 0
                }
                state.queue.append(message)
            }
            return state.handOff()
        }
        if let handOff {
            handOff.0.resume(returning: handOff.1)
        }
    }

    /// The last message: queued after whatever is pending, regardless of capacity.
    func end(with terminal: ObservationMessage) {
        let handOff = state.withLock { state -> (CheckedContinuation<ObservationMessage?, Never>, ObservationMessage)? in
            guard !state.closed else { return nil }
            if state.pendingDropped > 0 {
                state.queue.append(.dropped(count: state.pendingDropped))
                state.pendingDropped = 0
            }
            state.queue.append(terminal)
            state.closed = true
            return state.handOff()
        }
        if let handOff {
            handOff.0.resume(returning: handOff.1)
        }
    }

    /// The subscriber closed: whatever is pending is discarded and the stream ends.
    func finish() {
        let waiter = state.withLock { state -> CheckedContinuation<ObservationMessage?, Never>? in
            state.closed = true
            state.queue.removeAll()
            state.pendingDropped = 0
            let waiter = state.waiter
            state.waiter = nil
            return waiter
        }
        waiter?.resume(returning: nil)
    }

    private func next() async -> ObservationMessage? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ObservationMessage?, Never>) in
                let ready = state.withLock { state -> ObservationMessage?? in
                    if !state.queue.isEmpty { return .some(state.queue.removeFirst()) }
                    if state.closed { return .some(nil) }
                    state.waiter = continuation
                    return .none
                }
                if let ready {
                    continuation.resume(returning: ready)
                }
            }
        } onCancel: {
            self.consumerCancelled()
        }
    }

    private func consumerCancelled() {
        let (waiter, first) = state.withLock { state -> (CheckedContinuation<ObservationMessage?, Never>?, Bool) in
            let first = !state.consumerCancelled
            state.consumerCancelled = true
            state.closed = true
            state.queue.removeAll()
            state.pendingDropped = 0
            let waiter = state.waiter
            state.waiter = nil
            return (waiter, first)
        }
        waiter?.resume(returning: nil)
        if first {
            onConsumerCancelled()
        }
    }
}
