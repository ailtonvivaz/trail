import Foundation
import TrailRuntime

/// What one shared observation watches: a topic, the device for device-scoped topics, and the
/// topic's parameters. Subscribers asking for an equal key share one source.
struct ObservationKey: Hashable, Sendable {
    let topic: String
    let deviceID: DeviceID?
    let parameters: [String: String]

    init(topic: String, deviceID: DeviceID? = nil, parameters: [String: String] = [:]) {
        self.topic = topic
        self.deviceID = deviceID
        self.parameters = parameters
    }
}

/// A started source, type-erased to encoded JSON. `run` lives until it is cancelled or the source ends.
/// state: every emitted Data is a whole value (JSON object, encoded with sorted keys so equal values
/// are equal bytes). flow: every emitted Data is one event.
protocol ObservationFeed: Sendable {
    func run(emit: @escaping @Sendable (Data) async -> Void) async throws
}

/// The cursor a returning subscriber already holds: `position` is the revision (state) or the
/// last offset it saw (flow), valid only within `epoch`.
struct ObservationResume: Sendable, Hashable {
    let epoch: String
    let position: UInt64
}

/// What a subscriber gets first, before any message.
enum ObservationOpening: Sendable, Equatable {
    /// state: the current value.
    case value(epoch: String, revision: UInt64, body: Data)
    /// state: the subscriber's resume cursor is the current revision; it already has the value.
    case unchanged(epoch: String, revision: UInt64)
    /// flow: `offset` is the subscriber's position. With `resync` false, `replay` holds the
    /// events after it that it missed; with `resync` true the history it asked for is gone and
    /// `offset` is the current tip.
    case position(epoch: String, offset: UInt64, replay: [ObservationFlowEvent], resync: Bool)
}

struct ObservationFlowEvent: Sendable, Equatable {
    let offset: UInt64
    let body: Data
}

enum ObservationMessage: Sendable, Equatable {
    case state(revision: UInt64, observedAtMonotonicNanoseconds: UInt64, body: Data)
    case event(ObservationFlowEvent)
    /// flow: this many events were lost because the subscriber fell behind; always delivered
    /// before the next event.
    case dropped(count: Int)
    /// The observation is over for this subscriber. Always the last message.
    case ended(reason: ObservationEndReason, error: TrailError?)
}

enum ObservationEndReason: String, Sendable, CaseIterable {
    case sourceEnded
    case deviceGone
    case error
}

/// One subscriber's view of a shared observation. Closing it (or cancelling the task that
/// iterates `messages`) leaves the observation; the source stops once nobody is left.
struct ObservationSubscription: Sendable {
    let opening: ObservationOpening
    let messages: AsyncStream<ObservationMessage>
    private let closeOperation: @Sendable () async -> Void

    init(
        opening: ObservationOpening,
        messages: AsyncStream<ObservationMessage>,
        close: @escaping @Sendable () async -> Void
    ) {
        self.opening = opening
        self.messages = messages
        closeOperation = close
    }

    /// Idempotent.
    func close() async {
        await closeOperation()
    }
}

/// One live shared observation, for diagnostics and tests. An observation inside its linger
/// shows with zero subscribers.
struct ObservationInventoryEntry: Sendable, Hashable {
    let key: ObservationKey
    let topicClass: ObservationTopicClass
    let subscribers: Int
    let epoch: String
}
