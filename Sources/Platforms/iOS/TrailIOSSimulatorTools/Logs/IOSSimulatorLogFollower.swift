import Foundation
import Subprocess
import TrailIOSSimulator
import TrailRuntime

enum IOSSimulatorLogSourceEvent: Sendable {
    case line(String)
    case dropped(count: Int, reason: LogFollowSourceDropReason)
}

enum LogFollowSourceDropReason: Sendable {
    case bufferOverflow
    case oversizedLine
}

struct IOSSimulatorLogLineSource: Sendable {
    let events: AsyncThrowingStream<IOSSimulatorLogSourceEvent, any Error>
    private let closeOperation: @Sendable () async -> Void

    init(
        events: AsyncThrowingStream<IOSSimulatorLogSourceEvent, any Error>,
        close: @escaping @Sendable () async -> Void
    ) {
        self.events = events
        self.closeOperation = close
    }

    func close() async {
        await closeOperation()
    }
}

protocol IOSSimulatorLogFollowing: Sendable {
    func open(
        _ command: SimulatorCommand,
        maximumLineBytes: Int,
        bufferCapacity: Int
    ) async throws -> IOSSimulatorLogLineSource
}

struct SubprocessIOSSimulatorLogFollower: IOSSimulatorLogFollowing {
    func open(
        _ command: SimulatorCommand,
        maximumLineBytes: Int,
        bufferCapacity: Int
    ) async throws -> IOSSimulatorLogLineSource {
        guard maximumLineBytes > 0, bufferCapacity > 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "Log follow source bounds must be positive."
            )
        }

        let (events, continuation) = AsyncThrowingStream<
            IOSSimulatorLogSourceEvent,
            any Error
        >.makeStream(bufferingPolicy: .bufferingOldest(bufferCapacity))
        let state = IOSSimulatorLogFollowTaskState()
        let task = Task {
            var emitter = IOSSimulatorLogSourceEmitter(continuation: continuation)
            do {
                SpawnLedger.shared.recordStart(
                    executable: command.executable,
                    arguments: command.arguments
                )
                let outcome = try await Subprocess.run(
                    .name(command.executable),
                    arguments: Arguments(command.arguments),
                    environment: try environment(for: command),
                    platformOptions: platformOptions(),
                    preferredBufferSize: Self.outputReadSize(maximumLineBytes: maximumLineBytes)
                ) { _, standardInput, standardOutput, standardError in
                    try await standardInput.finish()
                    async let errorText = captureStandardError(standardError, limit: 64 * 1_024)

                    var framer = IOSSimulatorLogLineFramer(maximumLineBytes: maximumLineBytes)
                    for try await buffer in standardOutput {
                        try Task.checkCancellation()
                        let framed = buffer.withUnsafeBytes { bytes in
                            framer.consume(bytes.bindMemory(to: UInt8.self))
                        }
                        for event in framed {
                            emitter.emit(event)
                        }
                    }
                    for event in framer.finish() {
                        emitter.emit(event)
                    }
                    return try await errorText
                }

                switch outcome.terminationStatus {
                case .exited(0):
                    emitter.finish()
                case let .exited(code):
                    emitter.finish(throwing: TrailError(
                        code: .hostTransportUnavailable,
                        message: "The iOS Simulator log stream exited unexpectedly.",
                        retryable: true,
                        details: [
                            .init(key: "exitCode", value: String(code)),
                            .init(key: "stderr", value: String(outcome.value.prefix(4_096))),
                        ]
                    ))
                case let .signaled(signal):
                    if Task.isCancelled {
                        emitter.finish()
                    } else {
                        emitter.finish(throwing: TrailError(
                            code: .hostTransportUnavailable,
                            message: "The iOS Simulator log stream was terminated unexpectedly.",
                            retryable: true,
                            details: [.init(key: "signal", value: String(signal))]
                        ))
                    }
                }
            } catch is CancellationError {
                emitter.finish()
            } catch {
                emitter.finish(throwing: error)
            }
        }
        await state.install(task)
        return IOSSimulatorLogLineSource(
            events: events,
            close: { await state.close() }
        )
    }

    /// swift-subprocess's DispatchIO backend completes an `AsyncBufferSequence` read only once the
    /// requested length is satisfied (or EOF). `log stream` is long-lived, so a quiet line (a crash
    /// line under a narrow predicate, a quiet app's log) would stay invisible until 64 KiB piled up.
    /// A one-byte read keeps the stream live; the line framer still coalesces bytes and applies the
    /// line bound. Same rule as `AndroidLogFollower`.
    static func outputReadSize(maximumLineBytes: Int) -> Int {
        #if os(macOS)
            1
        #else
            min(maximumLineBytes, 64 * 1_024)
        #endif
    }

    private func environment(for command: SimulatorCommand) throws -> Environment {
        var overrides: [Environment.Key: String?] = [:]
        for (name, value) in command.environment {
            guard let key = Environment.Key(rawValue: name) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A subprocess environment key is invalid.",
                    details: [.init(key: "environmentKey", value: name)]
                )
            }
            overrides[key] = value
        }
        return Environment.inherit.updating(overrides)
    }

    private func platformOptions() -> PlatformOptions {
        var options = PlatformOptions()
        options.processGroupID = 0
        options.teardownSequence = [
            .send(signal: .interrupt, allowedDurationToNextStep: .seconds(1)),
            .gracefulShutDown(allowedDurationToNextStep: .seconds(1)),
        ]
        return options
    }

    private func captureStandardError(
        _ source: AsyncBufferSequence,
        limit: Int
    ) async throws -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(min(limit, 4_096))
        for try await buffer in source {
            try Task.checkCancellation()
            guard bytes.count < limit else { continue }
            buffer.withUnsafeBytes { raw in
                let remaining = limit - bytes.count
                bytes.append(contentsOf: raw.bindMemory(to: UInt8.self).prefix(remaining))
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

private actor IOSSimulatorLogFollowTaskState {
    private var task: Task<Void, Never>?
    private var closed = false

    func install(_ task: Task<Void, Never>) async {
        if closed {
            task.cancel()
            await task.value
        } else {
            self.task = task
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        let task = self.task
        self.task = nil
        task?.cancel()
        await task?.value
    }
}

private struct IOSSimulatorLogSourceEmitter {
    private let continuation: AsyncThrowingStream<
        IOSSimulatorLogSourceEvent,
        any Error
    >.Continuation
    private var pendingOverflowCount = 0
    private var terminated = false

    init(
        continuation: AsyncThrowingStream<IOSSimulatorLogSourceEvent, any Error>.Continuation
    ) {
        self.continuation = continuation
    }

    mutating func emit(_ event: IOSSimulatorLogLineFramer.Event) {
        guard !terminated else { return }
        if pendingOverflowCount > 0 {
            switch continuation.yield(.dropped(
                count: pendingOverflowCount,
                reason: .bufferOverflow
            )) {
            case .enqueued:
                pendingOverflowCount = 0
            case .dropped:
                return
            case .terminated:
                terminated = true
                return
            @unknown default:
                return
            }
        }

        let sourceEvent: IOSSimulatorLogSourceEvent = switch event {
        case let .line(line): .line(line)
        case .oversized: .dropped(count: 1, reason: .oversizedLine)
        }
        switch continuation.yield(sourceEvent) {
        case .enqueued:
            break
        case .dropped:
            pendingOverflowCount = pendingOverflowCount == Int.max
                ? Int.max
                : pendingOverflowCount + 1
        case .terminated:
            terminated = true
        @unknown default:
            break
        }
    }

    mutating func finish(throwing error: (any Error)? = nil) {
        guard !terminated else { return }
        if pendingOverflowCount > 0 {
            let result = continuation.yield(.dropped(
                count: pendingOverflowCount,
                reason: .bufferOverflow
            ))
            if case .dropped = result {
                terminated = true
                continuation.finish(throwing: error ?? TrailError(
                    code: .hostTransportUnavailable,
                    message: "The native log source overflow could not be delivered.",
                    retryable: true
                ))
                return
            }
        }
        terminated = true
        continuation.finish(throwing: error)
    }
}

private struct IOSSimulatorLogLineFramer {
    enum Event {
        case line(String)
        case oversized
    }

    private let maximumLineBytes: Int
    private var pending: [UInt8] = []
    private var discardingOversizedLine = false

    init(maximumLineBytes: Int) {
        self.maximumLineBytes = maximumLineBytes
        pending.reserveCapacity(min(maximumLineBytes, 64 * 1_024))
    }

    mutating func consume(_ bytes: UnsafeBufferPointer<UInt8>) -> [Event] {
        var events: [Event] = []
        for byte in bytes {
            if discardingOversizedLine {
                if byte == 0x0A {
                    discardingOversizedLine = false
                    events.append(.oversized)
                }
                continue
            }
            if byte == 0x0A {
                if pending.last == 0x0D { pending.removeLast() }
                if !pending.isEmpty {
                    events.append(.line(String(decoding: pending, as: UTF8.self)))
                }
                pending.removeAll(keepingCapacity: true)
                continue
            }
            pending.append(byte)
            if pending.count > maximumLineBytes {
                pending.removeAll(keepingCapacity: true)
                discardingOversizedLine = true
            }
        }
        return events
    }

    mutating func finish() -> [Event] {
        if discardingOversizedLine {
            discardingOversizedLine = false
            return [.oversized]
        }
        guard !pending.isEmpty else { return [] }
        if pending.last == 0x0D { pending.removeLast() }
        defer { pending.removeAll(keepingCapacity: true) }
        return pending.isEmpty ? [] : [.line(String(decoding: pending, as: UTF8.self))]
    }
}
