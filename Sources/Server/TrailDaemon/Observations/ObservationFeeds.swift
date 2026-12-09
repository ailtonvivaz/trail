import Foundation

/// A `state` feed from a typed source: every value is encoded with sorted keys, so equal values
/// are equal bytes and the hub's deduplication sees them as the same.
struct StateObservationFeed<Value: Encodable & Sendable>: ObservationFeed {
    private let source: ObservationEncodingSource<Value>

    /// `values` is called once when the hub starts the feed; its first element is the current value.
    init(values: @escaping @Sendable () async throws -> AsyncThrowingStream<Value, any Error>) {
        source = .throwing(values)
    }

    private init(source: ObservationEncodingSource<Value>) {
        self.source = source
    }

    func run(emit: @escaping @Sendable (Data) async -> Void) async throws {
        try await source.run(emit: emit)
    }
}

/// A `flow` feed from a typed source: every element is one event, encoded with sorted keys.
struct FlowObservationFeed<Event: Encodable & Sendable>: ObservationFeed {
    private let source: ObservationEncodingSource<Event>

    /// `events` is called once when the hub starts the feed.
    init(events: @escaping @Sendable () async throws -> AsyncThrowingStream<Event, any Error>) {
        source = .throwing(events)
    }

    private init(source: ObservationEncodingSource<Event>) {
        self.source = source
    }

    /// The same, from a source whose stream cannot fail once open.
    static func stream(_ events: @escaping @Sendable () async throws -> AsyncStream<Event>) -> Self {
        Self(source: .nonThrowing(events))
    }

    func run(emit: @escaping @Sendable (Data) async -> Void) async throws {
        try await source.run(emit: emit)
    }
}

/// The typed stream behind a feed and its encoding to the bytes the hub shares.
private enum ObservationEncodingSource<Element: Encodable & Sendable>: Sendable {
    case throwing(@Sendable () async throws -> AsyncThrowingStream<Element, any Error>)
    case nonThrowing(@Sendable () async throws -> AsyncStream<Element>)

    /// Returns when the stream ends (or the feed task is cancelled, which ends it); a value that
    /// does not encode is the feed's failure.
    func run(emit: @escaping @Sendable (Data) async -> Void) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        switch self {
        case .throwing(let makeStream):
            for try await element in try await makeStream() {
                let body = try encoder.encode(element)
                await emit(body)
            }
        case .nonThrowing(let makeStream):
            for await element in try await makeStream() {
                let body = try encoder.encode(element)
                await emit(body)
            }
        }
    }
}
