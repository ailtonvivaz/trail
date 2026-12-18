import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// A watch-only screen stream that outlives the stretch it shows. When the watched stretch ends
/// (the holding Session moved to a new generation, the holder handed the device to another Trail,
/// or this daemon took it), the viewer's connection stays open and the next stretch is opened in
/// its place, so the mirror keeps following the device instead of freezing on the last frame.
///
/// A stretch that fails without a retry (another protocol, a malformed frame) ends the stream with
/// that failure, and so does a next stretch that cannot open.
enum FollowingWatchStream {
    static func make(
        first: ScreenStream,
        openNext: @escaping @Sendable () async throws -> ScreenStream
    ) -> ScreenStream {
        let follower = WatchStretchFollower(current: first, openNext: openNext)
        return ScreenStream(
            streamID: "stream-watch-\(UUID().uuidString.lowercased())",
            deviceID: first.deviceID,
            sessionID: first.sessionID,
            generation: first.generation,
            codec: first.codec,
            next: { () async throws(ScreenStreamTerminal) -> ScreenStreamEvent? in
                try await follower.next()
            },
            requestKeyframe: { follower.requestKeyframe() },
            close: { await follower.close() }
        )
    }
}

private final class WatchStretchFollower: Sendable {
    private struct State: Sendable {
        var current: ScreenStream?
        var opening: Task<ScreenStream, any Error>?
        var closed = false
    }

    private static let logger = TrailLogger(.daemon, "screen-stream")

    private let state: Mutex<State>
    private let openNext: @Sendable () async throws -> ScreenStream

    init(current: ScreenStream, openNext: @escaping @Sendable () async throws -> ScreenStream) {
        state = Mutex(State(current: current))
        self.openNext = openNext
    }

    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        while true {
            guard let stretch = state.withLock({ $0.closed ? nil : $0.current }) else { return nil }
            do {
                if let event = try await stretch.next() { return event }
                Self.logger.debug("Watched stretch ended; following the device", [
                    "device": .public(stretch.deviceID),
                    "generation": .public(stretch.generation),
                ])
            } catch {
                guard error.error.retryable else { throw error }
                Self.logger.debug("Watched stretch failed; following the device", [
                    "device": .public(stretch.deviceID),
                    "error": .error(error.error),
                ])
            }
            guard try await replace(stretch) else { return nil }
        }
    }

    func requestKeyframe() {
        state.withLock { $0.current }?.requestKeyframe()
    }

    func close() async {
        let (current, opening) = state.withLock { state in
            state.closed = true
            let current = state.current
            state.current = nil
            return (current, state.opening)
        }
        opening?.cancel()
        await current?.close()
    }

    /// Closes the ended stretch and opens the next one. False when the viewer closed meanwhile.
    private func replace(_ ended: ScreenStream) async throws(ScreenStreamTerminal) -> Bool {
        await ended.close()
        let openNext = openNext
        let opening = Task { try await openNext() }
        let proceeds = state.withLock { state in
            guard !state.closed else { return false }
            state.current = nil
            state.opening = opening
            return true
        }
        guard proceeds else {
            opening.cancel()
            if let late = try? await opening.value { await late.close() }
            return false
        }
        let result = await opening.result
        let closed = state.withLock { state in
            state.opening = nil
            if !state.closed, case let .success(stretch) = result { state.current = stretch }
            return state.closed
        }
        switch result {
        case let .success(stretch):
            if closed {
                await stretch.close()
                return false
            }
            stretch.requestKeyframe()
            return true
        case let .failure(error):
            if closed || error is CancellationError { return false }
            throw ScreenStreamTerminal.producerFailure((error as? TrailError) ?? TrailError(
                code: .hostTransportUnavailable,
                message: "The next watched screen stream could not open.",
                retryable: true
            ))
        }
    }
}
