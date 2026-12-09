import Foundation
import TrailClient
import TrailLogging

/// One element of an observation as the client UI sees it: the daemon's live state, already mapped
/// to the model the controllers keep.
///
/// The shared connection under `TrailClient.observe` reconnects and resubscribes by itself, so a
/// consumer only reacts to these elements; it never reopens, retries or backs off.
public enum AppObserved<Value: Sendable>: Sendable {
    /// State: the current value and every change. Flow: one event, in order.
    case value(Value)
    /// Flow only: events were lost (dropped for a slow reader, or a history gap the daemon could
    /// not replay). Whoever depends on them reloads.
    case gap
    /// The connection to the daemon was lost and is being re-established; the last value may be
    /// old. The error is the client's, so each app maps it to its own presentation.
    case stale(any Error)
    /// Reconnected and nothing changed: the last value stands.
    case current
}

/// The one translation from the client's observation stream to `AppObserved`, for every app that
/// follows a topic (the Desktop's services and the remote client's), so the markers cannot drift.
public enum AppObservation {
    /// Pulls one element from the client each time the consumer asks for one and holds nothing
    /// itself: the client's own buffering (latest-only for state topics) is the only buffer, so a
    /// slow consumer reads the newest pending value, and markers keep their place among the values.
    public static func stream<Wire: Sendable, Value: Sendable>(
        _ upstream: AsyncThrowingStream<TrailObserved<Wire>, any Error>,
        topic: String,
        map: @escaping @Sendable (Wire) -> Value
    ) -> AsyncThrowingStream<AppObserved<Value>, any Error> {
        pulling(upstream, topic: topic) { element($0, topic: topic, map: map) }
    }

    /// Turns each element of `upstream` into one of the result, pulled one at a time when the
    /// consumer asks: nothing is buffered here, so the upstream's own buffering policy holds. An
    /// app that keeps its own element type (the Desktop's `DesktopObserved`) maps `stream`'s
    /// output with this instead of translating the client's markers a second time.
    public static func pulling<Input: Sendable, Output: Sendable>(
        _ upstream: AsyncThrowingStream<Input, any Error>,
        topic: String,
        transform: @escaping @Sendable (Input) -> Output
    ) -> AsyncThrowingStream<Output, any Error> {
        let source = Source(upstream)
        return AsyncThrowingStream<Output, any Error>(unfolding: {
            let input: Input?
            do {
                input = try await source.next()
            } catch is CancellationError {
                AppUILog.state.debug("Observation mapping cancelled topic=\(topic, privacy: .private)")
                return nil
            } catch {
                AppUILog.state.debug("Observation ended topic=\(topic, privacy: .private) code=\(error: error)")
                throw error
            }
            return input.map(transform)
        })
    }

    private static func element<Wire: Sendable, Value: Sendable>(
        _ observed: TrailObserved<Wire>,
        topic: String,
        map: (Wire) -> Value
    ) -> AppObserved<Value> {
        switch observed {
        case let .value(wire, _):
            return .value(map(wire))
        case let .event(wire, _):
            return .value(map(wire))
        case let .dropped(count):
            AppUILog.state.debug(
                "Observation dropped events topic=\(topic, privacy: .private) count=\(count, privacy: .public)"
            )
            return .gap
        case .resynchronized:
            AppUILog.state.debug("Observation history could not be replayed topic=\(topic, privacy: .private)")
            return .gap
        case let .stale(error):
            AppUILog.state.debug(
                "Observation stale while the client reconnects topic=\(topic, privacy: .private) code=\(error: error)"
            )
            return .stale(error)
        case .current:
            return .current
        }
    }

    /// The client's iterator for one observation. An `AsyncThrowingStream(unfolding:)` asks for one
    /// element at a time and never asks again before the previous request returned, so the iterator
    /// is never used by two tasks at once; dropping the mapped stream drops this, and with it the
    /// client's subscription.
    private final class Source<Element: Sendable>: @unchecked Sendable {
        private var iterator: AsyncThrowingStream<Element, any Error>.AsyncIterator

        init(_ upstream: AsyncThrowingStream<Element, any Error>) {
            iterator = upstream.makeAsyncIterator()
        }

        func next() async throws -> Element? {
            try await iterator.next()
        }
    }
}
