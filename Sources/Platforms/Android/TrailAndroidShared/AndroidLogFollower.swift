import Foundation
import Subprocess
import TrailRuntime

package enum AndroidLogSourceEvent: Sendable {
    case line(String)
    case dropped(count: Int, reason: AndroidLogSourceDropReason)
}

package enum AndroidLogSourceDropReason: Sendable {
    case bufferOverflow
    case oversizedLine
}

package struct AndroidLogLineSource: Sendable {
    package let events: AsyncThrowingStream<AndroidLogSourceEvent, any Error>
    private let closeOperation: @Sendable () async -> Void

    package init(
        events: AsyncThrowingStream<AndroidLogSourceEvent, any Error>,
        close: @escaping @Sendable () async -> Void,
    ) {
        self.events = events
        closeOperation = close
    }

    package func close() async {
        await closeOperation()
    }
}

package protocol AndroidLogFollowing: Sendable {
    func open(
        _ command: AndroidCommand,
        maximumLineBytes: Int,
        bufferCapacity: Int,
    ) async throws -> AndroidLogLineSource
}

/// Owns one forward-only `adb logcat` subprocess. Cancellation executes swift-subprocess's
/// teardown sequence and awaits the task, so `close()` returns only after `adb` is reaped.
package struct AndroidSubprocessLogFollower: AndroidLogFollowing {
    private let terminationTimeoutNanoseconds: UInt64

    package init(terminationTimeoutNanoseconds: UInt64 = 5_000_000_000) {
        self.terminationTimeoutNanoseconds = max(1, terminationTimeoutNanoseconds)
    }

    package func open(
        _ command: AndroidCommand,
        maximumLineBytes: Int,
        bufferCapacity: Int,
    ) async throws -> AndroidLogLineSource {
        guard maximumLineBytes > 0, bufferCapacity > 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "Android log follow bounds must be positive.",
            )
        }

        let pair = AsyncThrowingStream<
            AndroidLogSourceEvent,
            any Error
        >.makeStream(bufferingPolicy: .bufferingOldest(bufferCapacity))
        let state = AndroidLogFollowTaskState()
        let task = Task {
            var emitter = AndroidLogSourceEmitter(continuation: pair.continuation)
            do {
                SpawnLedger.shared.recordStart(
                    executable: command.executable,
                    arguments: command.arguments
                )
                let outcome = try await Subprocess.run(
                    .name(command.executable),
                    arguments: Arguments(command.arguments),
                    environment: environment(for: command),
                    platformOptions: platformOptions(),
                    preferredBufferSize: outputReadSize(maximumLineBytes: maximumLineBytes),
                ) { _, standardInput, standardOutput, standardError in
                    try await standardInput.finish()
                    async let errorText = captureStandardError(
                        standardError,
                        limit: 64 * 1024,
                    )
                    var framer = AndroidLogLineFramer(maximumLineBytes: maximumLineBytes)
                    for try await buffer in standardOutput {
                        try Task.checkCancellation()
                        let events = buffer.withUnsafeBytes { rawBytes in
                            framer.consume(rawBytes.bindMemory(to: UInt8.self))
                        }
                        for event in events {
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
                    androidLogFollowDebug(
                        "android_logcat_follow_exited",
                        [
                            "exitCode": "\(code)",
                            "stderr": "\(String(outcome.value.prefix(4096)))",
                        ]
                    )
                    emitter.finish(throwing: TrailError(
                        code: .hostTransportUnavailable,
                        message: "The Android log stream exited unexpectedly.",
                        retryable: true,
                        details: [.init(key: "exitCode", value: String(code))],
                    ))
                case let .signaled(signal):
                    if Task.isCancelled {
                        emitter.finish()
                    } else {
                        androidLogFollowDebug(
                            "android_logcat_follow_signaled",
                            ["signal": "\(signal)"]
                        )
                        emitter.finish(throwing: TrailError(
                            code: .hostTransportUnavailable,
                            message: "The Android log stream was terminated unexpectedly.",
                            retryable: true,
                            details: [.init(key: "signal", value: String(signal))],
                        ))
                    }
                }
            } catch is CancellationError {
                emitter.finish()
            } catch {
                androidLogFollowDebug(
                    "android_logcat_follow_failed",
                    ["errorType": "\(String(reflecting: type(of: error)))"]
                )
                emitter.finish(throwing: TrailError(
                    code: .hostTransportUnavailable,
                    message: "The Android log stream failed.",
                    retryable: true,
                    details: [
                        .init(key: "causeType", value: String(reflecting: type(of: error))),
                    ],
                ))
            }
        }
        await state.install(task)
        pair.continuation.onTermination = { @Sendable _ in
            Task { await state.close() }
        }
        return AndroidLogLineSource(events: pair.stream) {
            await state.close()
        }
    }

    private func environment(for command: AndroidCommand) throws -> Environment {
        var overrides: [Environment.Key: String?] = [:]
        for (name, value) in command.environment {
            guard let key = Environment.Key(rawValue: name) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "An Android log subprocess environment key is invalid.",
                    details: [.init(key: "environmentKey", value: name)],
                )
            }
            overrides[key] = value
        }
        return Environment.inherit.updating(overrides)
    }

    private func platformOptions() -> PlatformOptions {
        var options = PlatformOptions()
        #if os(Windows)
            options.teardownSequence = [
                .gracefulShutDown(allowedDurationToNextStep: teardownDuration()),
            ]
        #else
            let stepDuration = teardownDuration(divisor: 2)
            options.teardownSequence = [
                .send(signal: .interrupt, allowedDurationToNextStep: stepDuration),
                .gracefulShutDown(allowedDurationToNextStep: stepDuration),
            ]
        #endif
        return options
    }

    private func outputReadSize(maximumLineBytes: Int) -> Int {
        #if os(macOS)
            // swift-subprocess's DispatchIO backend completes an `AsyncBufferSequence` read
            // after the requested length is satisfied (or EOF). `adb logcat` is long-lived,
            // so a quiet short record would otherwise remain invisible indefinitely. A
            // one-byte read keeps the stream genuinely live; the line framer still coalesces
            // bytes and applies the public record bound before emitting an event.
            1
        #else
            min(maximumLineBytes, 64 * 1024)
        #endif
    }

    private func teardownDuration(divisor: UInt64 = 1) -> Duration {
        let divided = max(1, terminationTimeoutNanoseconds / max(1, divisor))
        return .nanoseconds(Int64(min(divided, UInt64(Int64.max))))
    }

    private func captureStandardError(
        _ source: AsyncBufferSequence,
        limit: Int,
    ) async throws -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(min(limit, 4096))
        for try await buffer in source {
            try Task.checkCancellation()
            guard bytes.count < limit else { continue }
            buffer.withUnsafeBytes { rawBytes in
                bytes.append(contentsOf: rawBytes.bindMemory(to: UInt8.self).prefix(
                    limit - bytes.count,
                ))
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

private actor AndroidLogFollowTaskState {
    private var task: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?

    func install(_ task: Task<Void, Never>) async {
        if cleanupTask != nil {
            task.cancel()
            await task.value
        } else {
            self.task = task
        }
    }

    func close() async {
        if let cleanupTask {
            await cleanupTask.value
            return
        }
        let task = task
        self.task = nil
        let cleanupTask = Task {
            task?.cancel()
            await task?.value
        }
        self.cleanupTask = cleanupTask
        await cleanupTask.value
    }
}

private struct AndroidLogSourceEmitter {
    private let continuation: AsyncThrowingStream<
        AndroidLogSourceEvent,
        any Error
    >.Continuation
    private var pendingOverflowCount = 0
    private var terminated = false

    init(
        continuation: AsyncThrowingStream<AndroidLogSourceEvent, any Error>.Continuation,
    ) {
        self.continuation = continuation
    }

    mutating func emit(_ event: AndroidLogLineFramer.Event) {
        guard !terminated else { return }
        flushPendingOverflowIfPossible()
        guard !terminated else { return }

        let sourceEvent: AndroidLogSourceEvent = switch event {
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
        flushPendingOverflowIfPossible()
        guard !terminated else { return }
        if pendingOverflowCount > 0 {
            terminated = true
            continuation.finish(throwing: error ?? TrailError(
                code: .hostTransportUnavailable,
                message: "The Android log source overflow could not be delivered.",
                retryable: true,
            ))
            return
        }
        terminated = true
        continuation.finish(throwing: error)
    }

    private mutating func flushPendingOverflowIfPossible() {
        guard pendingOverflowCount > 0 else { return }
        switch continuation.yield(.dropped(
            count: pendingOverflowCount,
            reason: .bufferOverflow,
        )) {
        case .enqueued:
            pendingOverflowCount = 0
        case .dropped:
            return
        case .terminated:
            terminated = true
        @unknown default:
            return
        }
    }
}

package struct AndroidLogLineFramer: Sendable {
    package enum Event: Sendable {
        case line(String)
        case oversized
    }

    private let maximumLineBytes: Int
    private var pending: [UInt8] = []
    private var discardingOversizedLine = false

    package init(maximumLineBytes: Int) {
        self.maximumLineBytes = maximumLineBytes
        pending.reserveCapacity(min(maximumLineBytes, 64 * 1024))
    }

    package mutating func consume(_ bytes: UnsafeBufferPointer<UInt8>) -> [Event] {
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
                // A CR at payloadLimit+1 may still be the framing half of CRLF. Keep it
                // provisionally; the next byte either accepts it as framing (`\n`) or proves
                // the record oversized and enters discard mode.
                if pending.count == maximumLineBytes + 1, byte == 0x0D {
                    continue
                }
                pending.removeAll(keepingCapacity: true)
                discardingOversizedLine = true
            }
        }
        return events
    }

    package mutating func finish() -> [Event] {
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

/// Best-effort diagnostics of the follower, in the `android.logs` category.
private func androidLogFollowDebug(_ event: String, _ context: [String: String]) {
    let fields = context.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    AndroidLog.logs.debug("\(event, privacy: .private) \(fields, privacy: .private)")
}
