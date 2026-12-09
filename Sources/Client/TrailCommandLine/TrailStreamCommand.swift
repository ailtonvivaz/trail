import ArgumentParser
import Foundation
import Synchronization
import TrailClient

struct StreamCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stream",
        abstract: "Observe the encoded screen stream without decoding or saving it."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(
        name: [.customLong("duration"), .customLong("duration-seconds")],
        help: "Stop after this positive number of seconds (default: 5)."
    )
    var durationSeconds: Double?

    @Flag(name: .long, help: "Emit stream events as NDJSON.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "stream", json: json) { environment, output in
            let duration = try validatedStreamDuration(seconds: durationSeconds ?? 5)
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let stream = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Opening stream…"
            ) {
                try await environment.openScreenStream(selected.deviceID)
            }

            let consumption = await consumeStream(
                stream,
                duration: duration,
                json: json,
                environment: environment,
                output: output
            )
            var operationError = consumption.error

            if !consumption.closeInvoked {
                do {
                    try await stream.close()
                } catch {
                    if let operationError {
                        // A stream that already ended in an error rethrows that same terminal
                        // error from close: it is the stream's failure, not a cleanup one.
                        if !Self.isSameTerminal(error, as: operationError) {
                            output.cleanupFailure(error, operation: "Screen stream close")
                        }
                    } else {
                        operationError = error
                    }
                }
            }

            if let operationError {
                throw operationError
            }
            if let termination = consumption.termination {
                try output.streamStopped(termination, json: json)
            }
        }
    }
}

extension StreamCommand {
    static func isSameTerminal(_ closeError: any Error, as streamError: any Error) -> Bool {
        guard let closeError = closeError as? TrailClientError,
              let streamError = streamError as? TrailClientError
        else { return false }
        return closeError.code == streamError.code
            && closeError.correlationID == streamError.correlationID
            && closeError.message == streamError.message
    }
}

enum StreamTermination: String, Sendable {
    case interrupted
    case durationElapsed = "duration_elapsed"
    case remoteClosed
}

private struct RemoteStreamClosed: Error {}

private struct StreamConsumption {
    let termination: StreamTermination?
    let error: (any Error)?
    let closeInvoked: Bool
}

private func consumeStream(
    _ stream: TrailCommandScreenStream,
    duration: Duration,
    json: Bool,
    environment: TrailCommandEnvironment,
    output: TrailCommandOutput
) async -> StreamConsumption {
    var closeInvoked = false
    let cadence = StreamCadenceTracker()
    do {
        let termination = try await withThrowingTaskGroup(of: StreamTermination.self) { group in
            group.addTask {
                do {
                    try await stream.consumeEvents { event in
                        try output.streamEvent(
                            event,
                            cadence: cadence.observe(event),
                            json: json
                        )
                        if case .closed = event {
                            throw RemoteStreamClosed()
                        }
                    }
                } catch is RemoteStreamClosed {
                    return .remoteClosed
                }
                throw TrailClientError(
                    code: .daemonUnavailable,
                    message: "The screen stream ended without a terminal event.",
                    retryable: true
                )
            }
            group.addTask {
                await environment.waitForInterrupt()
                try Task.checkCancellation()
                return .interrupted
            }
            group.addTask {
                try await environment.waitForDuration(duration)
                try Task.checkCancellation()
                return .durationElapsed
            }

            guard let first = try await group.next() else {
                throw TrailClientError(
                    code: .internal,
                    message: "The screen stream had no active event or termination task."
                )
            }
            if first == .remoteClosed {
                group.cancelAll()
                return StreamTermination.remoteClosed
            }

            // Keep the event consumer alive while close releases the connection-scoped lease.
            // Cancelling it first makes the Client terminal and turns a clean close into cancelled.
            closeInvoked = true
            try await stream.close()
            while let result = try await group.next() {
                if result == .remoteClosed {
                    group.cancelAll()
                    return first
                }
            }
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The screen stream closed without a terminal event.",
                retryable: true
            )
        }
        return StreamConsumption(
            termination: termination,
            error: nil,
            closeInvoked: closeInvoked
        )
    } catch {
        return StreamConsumption(
            termination: nil,
            error: error,
            closeInvoked: closeInvoked
        )
    }
}

struct StreamCadenceSnapshot: Equatable, Sendable {
    let observedFrameCount: UInt64
    let elapsedNanoseconds: UInt64
    let averageIntervalNanoseconds: UInt64
    let averageFramesPerSecond: Double
}

final class StreamCadenceTracker: Sendable {
    private struct State: Sendable {
        var epoch: UInt64?
        var firstFrameTimestamp: UInt64?
        var lastFrameTimestamp: UInt64?
        var frameCount: UInt64 = 0
    }

    private let state = Mutex(State())

    func observe(_ event: ScreenStreamEvent) -> StreamCadenceSnapshot? {
        state.withLock { state in
            switch event {
            case let .opened(opened):
                if opened.reconnected {
                    Self.reset(&state)
                }
                return nil
            case let .ready(ready):
                guard state.epoch == ready.epoch.rawValue else { return nil }
                return Self.snapshot(state)
            case let .chunk(chunk):
                if state.epoch != chunk.epoch.rawValue {
                    Self.reset(&state, epoch: chunk.epoch.rawValue)
                }
                guard chunk.kind != .configuration else { return nil }
                Self.recordFrame(
                    timestamp: chunk.capturedAtMonotonicNanoseconds,
                    state: &state
                )
                return Self.snapshot(state)
            case let .statistics(statistics):
                guard state.epoch == statistics.epoch.rawValue else { return nil }
                return Self.snapshot(state)
            case .companion:
                // The cadence is the lit panel's; the companion panel only draws during a fold.
                return nil
            case .touch:
                // A touch carries no frame: the cadence does not move.
                return nil
            case .reconnecting:
                Self.reset(&state)
                return nil
            case .closed:
                return nil
            }
        }
    }

    private static func recordFrame(timestamp: UInt64, state: inout State) {
        if let last = state.lastFrameTimestamp, timestamp < last {
            reset(&state, epoch: state.epoch)
        }
        if state.firstFrameTimestamp == nil {
            state.firstFrameTimestamp = timestamp
        }
        state.lastFrameTimestamp = timestamp
        state.frameCount += 1
    }

    private static func snapshot(_ state: State) -> StreamCadenceSnapshot? {
        guard state.frameCount >= 2,
              let first = state.firstFrameTimestamp,
              let last = state.lastFrameTimestamp,
              last > first
        else {
            return nil
        }
        let intervalCount = state.frameCount - 1
        let elapsed = last - first
        return StreamCadenceSnapshot(
            observedFrameCount: state.frameCount,
            elapsedNanoseconds: elapsed,
            averageIntervalNanoseconds: elapsed / intervalCount,
            averageFramesPerSecond: Double(intervalCount) * 1_000_000_000 / Double(elapsed)
        )
    }

    private static func reset(_ state: inout State, epoch: UInt64? = nil) {
        state.epoch = epoch
        state.firstFrameTimestamp = nil
        state.lastFrameTimestamp = nil
        state.frameCount = 0
    }
}

func validatedStreamDuration(seconds: Double) throws -> Duration {
    let nanoseconds = seconds * 1_000_000_000
    guard seconds.isFinite,
          seconds > 0,
          nanoseconds <= Double(Int64.max)
    else {
        throw TrailClientError(
            code: .invalidArgument,
            message: "The stream duration must be a positive finite number of seconds.",
            details: [.init(key: "duration", value: String(seconds))]
        )
    }
    return .nanoseconds(Int64(nanoseconds.rounded(.up)))
}
