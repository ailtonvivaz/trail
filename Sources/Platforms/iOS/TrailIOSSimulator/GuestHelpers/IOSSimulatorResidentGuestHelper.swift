import Foundation
import Subprocess
import Synchronization
import TrailRuntime

/// A guest tool that stays alive in one Simulator and answers one request per line.
///
/// `simctl spawn` costs about a second per call (memory: simctl spawn latency), so a tool asked many
/// times a second (the VoiceOver reader: speech, cursor, commands) runs once and talks over its
/// standard input and output: one JSON request per line in, one JSON answer per line out. The tool
/// prints a first line when it is ready. It ends when its standard input closes, so a daemon that
/// dies takes it along.
///
/// Requests are serialized (one in flight). A process that dies is started again on the next
/// request; a request that times out ends the process, so a late answer never pairs with the next
/// request. A line that is a JSON object with an `event` key is not an answer: it is an
/// unsolicited event, delivered to `events()` and never paired with a request.
public actor IOSSimulatorResidentGuestHelper {
    /// What one resident run needs from the host: the built tool and the Simulator.
    public struct Launch: Sendable, Equatable {
        public let deviceUDID: String
        public let arguments: [String]

        public init(deviceUDID: String, arguments: [String] = []) {
            self.deviceUDID = deviceUDID
            self.arguments = arguments
        }
    }

    private let helper: IOSSimulatorGuestHelper
    private let launch: Launch
    private let xcrunPath: String
    private let launcher: any IOSSimulatorResidentProcessLaunching
    private let readyTimeout: Duration
    private let requestTimeout: Duration
    private var process: (any IOSSimulatorResidentProcess)?
    /// Processes started since this helper was created; a test and the log read it.
    public private(set) var launchCount = 0
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var closed = false

    public init(
        helper: IOSSimulatorGuestHelper,
        launch: Launch,
        xcrunPath: String,
        launcher: any IOSSimulatorResidentProcessLaunching = SubprocessResidentProcessLauncher(),
        readyTimeout: Duration = .seconds(15),
        requestTimeout: Duration = .seconds(10)
    ) {
        self.helper = helper
        self.launch = launch
        self.xcrunPath = xcrunPath
        self.launcher = launcher
        self.readyTimeout = readyTimeout
        self.requestTimeout = requestTimeout
    }

    /// Whether a process is running now (it may still have died since).
    public var isRunning: Bool { process != nil }

    /// Sends one request line and returns the answer line. `timeout` overrides the default for a
    /// request known to take longer (a press that navigates waits for the app).
    public func request(_ line: String, timeout: Duration? = nil) async throws -> String {
        precondition(!line.contains("\n"), "A resident helper request is one line.")
        await acquire()
        defer { release() }
        guard !closed else {
            throw TrailError(code: .sessionStale, message: "The iOS Simulator guest helper was closed.")
        }
        try Task.checkCancellation()
        let process = try await runningProcess()
        do {
            try await process.write(line)
        } catch {
            // Not delivered: the process is gone, and the request never reached it.
            await discard(process, reason: "write failed: \(String(describing: error))")
            throw Self.unavailable("The iOS Simulator guest helper stopped before the request.", error)
        }
        do {
            let answer = try await withTrailTimeout(
                nanoseconds: Self.nanoseconds(timeout ?? requestTimeout),
                operation: "ios-guest-helper-request"
            ) {
                try await process.nextLine()
            }
            guard let answer else {
                await discard(process, reason: "ended before answering")
                throw Self.outcomeUnknown("The iOS Simulator guest helper ended before answering.")
            }
            return answer
        } catch let error as TrailError where error.code == .actionOutcomeUnknown {
            throw error
        } catch {
            // Timeout, cancellation or a broken pipe after the request was written: the answer
            // might still come, so this process can never answer the next request.
            await discard(process, reason: "no answer: \(String(describing: error))")
            if error is CancellationError { throw error }
            throw Self.outcomeUnknown("The iOS Simulator guest helper did not answer in time.", cause: error)
        }
    }

    /// The unsolicited event lines of the running process (started now if none runs), each as the
    /// tool printed it. The stream ends with that process: a restart, a death or `close`, and the
    /// caller opens it again (the next process may need to be told to send events again).
    public func events() async throws -> AsyncStream<String> {
        await acquire()
        defer { release() }
        guard !closed else {
            throw TrailError(code: .sessionStale, message: "The iOS Simulator guest helper was closed.")
        }
        return try await runningProcess().events()
    }

    /// Ends the process now; the next request starts a new one.
    public func restart() async {
        await acquire()
        defer { release() }
        if let process { await discard(process, reason: "restart requested") }
    }

    /// Ends the process for good, without waiting for a request in flight: that one ends with
    /// the process (its caller gets an unknown outcome) instead of holding the Session's teardown.
    public func close() async {
        closed = true
        if let process { await discard(process, reason: "closed") }
    }

    private func runningProcess() async throws -> any IOSSimulatorResidentProcess {
        if let process { return process }
        let path = try await helper.ensureBuilt()
        let started = try await launcher.launch(
            SimulatorCommand(
                executable: xcrunPath,
                arguments: ["simctl", "spawn", launch.deviceUDID, path] + launch.arguments
            )
        )
        launchCount += 1
        do {
            let ready = try await withTrailTimeout(
                nanoseconds: Self.nanoseconds(readyTimeout),
                operation: "ios-guest-helper-ready"
            ) {
                try await started.nextLine()
            }
            guard let ready, Self.isReadyLine(ready) else {
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The iOS Simulator guest helper did not start.",
                    retryable: true,
                    details: [.init(key: "firstLine", value: String((ready ?? "<end>").prefix(512)))]
                )
            }
        } catch {
            await started.terminate()
            if error is CancellationError { throw error }
            if let error = error as? TrailError, error.code == .hostTransportUnavailable { throw error }
            throw Self.unavailable("The iOS Simulator guest helper did not start.", error)
        }
        IOSSimulatorLog.runtime.debug(
            "Resident guest helper started name=\(self.helper.recipe.name, privacy: .private) device=\(self.launch.deviceUDID, privacy: .id) launches=\(self.launchCount, privacy: .public)"
        )
        process = started
        return started
    }

    private func discard(_ process: any IOSSimulatorResidentProcess, reason: String) async {
        if self.process.map({ $0 === process }) ?? false { self.process = nil }
        IOSSimulatorLog.runtime.debug(
            "Resident guest helper ended name=\(self.helper.recipe.name, privacy: .private) device=\(self.launch.deviceUDID, privacy: .id) reason=\(reason, privacy: .private)"
        )
        await process.terminate()
    }

    /// The tool's first line: a JSON object with `"ready": true`.
    static func isReadyLine(_ line: String) -> Bool {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return object["ready"] as? Bool == true
    }

    private static func nanoseconds(_ duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        return UInt64(max(0, seconds)) * 1_000_000_000 + UInt64(max(0, attoseconds) / 1_000_000_000)
    }

    private func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    private static func unavailable(_ message: String, _ error: any Error) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: message,
            retryable: true,
            details: [.init(key: "cause", value: String(String(describing: error).prefix(512)))]
        )
    }

    private static func outcomeUnknown(_ message: String, cause: (any Error)? = nil) -> TrailError {
        var details: [TrailErrorDetail] = []
        if let cause { details.append(.init(key: "cause", value: String(String(describing: cause).prefix(512)))) }
        return TrailError(code: .actionOutcomeUnknown, message: message, details: details)
    }
}

// MARK: - Process

/// One running resident tool: lines in, lines out.
public protocol IOSSimulatorResidentProcess: AnyObject, Sendable {
    /// Writes one line (the newline is added). Throws when the process is gone.
    func write(_ line: String) async throws
    /// The next answer line the tool printed (never an event line); nil once it ended.
    func nextLine() async throws -> String?
    /// The event lines the tool prints from now on (see `IOSSimulatorResidentGuestHelper`); the
    /// stream ends when the process ends.
    func events() -> AsyncStream<String>
    /// Closes its input and ends it; waits until it is gone.
    func terminate() async
}

public protocol IOSSimulatorResidentProcessLaunching: Sendable {
    func launch(_ command: SimulatorCommand) async throws -> any IOSSimulatorResidentProcess
}

/// `simctl spawn` under swift-subprocess, with pipes kept open for the life of the tool.
public struct SubprocessResidentProcessLauncher: IOSSimulatorResidentProcessLaunching {
    /// A line longer than this is cut (the tool's answers are small JSON objects).
    static let maximumLineBytes = 1_024 * 1_024

    public init() {}

    public func launch(_ command: SimulatorCommand) async throws -> any IOSSimulatorResidentProcess {
        SubprocessResidentProcess(command: command, maximumLineBytes: Self.maximumLineBytes)
    }
}

final class SubprocessResidentProcess: IOSSimulatorResidentProcess, Sendable {
    private let outbound: AsyncStream<String>.Continuation
    private let lines = ResidentLineBuffer()
    private let eventLines = ResidentEventLines()
    private let task: Task<Void, Never>

    init(command: SimulatorCommand, maximumLineBytes: Int) {
        let (outboundStream, outbound) = AsyncStream<String>.makeStream()
        self.outbound = outbound
        let inboundContinuation = lines
        let eventLines = eventLines
        task = Task {
            defer { eventLines.finish() }
            do {
                var options = PlatformOptions()
                options.processGroupID = 0
                options.teardownSequence = [
                    .gracefulShutDown(allowedDurationToNextStep: .seconds(1)),
                ]
                let outcome = try await Subprocess.run(
                    .name(command.executable),
                    arguments: Arguments(command.arguments),
                    platformOptions: options,
                    // A one-byte read keeps a quiet line from waiting for a full buffer (memory:
                    // swift-subprocess reads with a full buffer).
                    preferredBufferSize: 1
                ) { _, standardInput, standardOutput, standardError in
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            for await line in outboundStream {
                                _ = try await standardInput.write(line + "\n")
                            }
                            try await standardInput.finish()
                        }
                        group.addTask {
                            var pending: [UInt8] = []
                            for try await buffer in standardOutput {
                                buffer.withUnsafeBytes { raw in
                                    for byte in raw.bindMemory(to: UInt8.self) {
                                        if byte == UInt8(ascii: "\n") {
                                            let line = String(decoding: pending, as: UTF8.self)
                                            if ResidentEventLines.isEvent(line) {
                                                eventLines.yield(line)
                                            } else {
                                                inboundContinuation.push(line)
                                            }
                                            pending.removeAll(keepingCapacity: true)
                                        } else if pending.count < maximumLineBytes {
                                            pending.append(byte)
                                        }
                                    }
                                }
                            }
                            inboundContinuation.finish()
                        }
                        group.addTask {
                            // Drained so a chatty tool never blocks on a full pipe; logged at debug.
                            var text: [UInt8] = []
                            for try await buffer in standardError {
                                buffer.withUnsafeBytes { raw in
                                    text.append(contentsOf: raw.bindMemory(to: UInt8.self).prefix(max(0, 4_096 - text.count)))
                                }
                            }
                            if !text.isEmpty {
                                IOSSimulatorLog.runtime.debug(
                                    "Resident guest helper stderr: \(String(decoding: text, as: UTF8.self), privacy: .private)"
                                )
                            }
                        }
                        // Output ending means the tool ended: stop writing to it.
                        try await group.next()
                        outbound.finish()
                        try await group.waitForAll()
                    }
                }
                IOSSimulatorLog.runtime.debug(
                    "Resident guest helper process ended status=\(String(describing: outcome.terminationStatus), privacy: .private)"
                )
                inboundContinuation.finish()
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Resident guest helper process failed: \(error: error)"
                )
                inboundContinuation.finish(failure: error)
            }
        }
    }

    func write(_ line: String) async throws {
        if case .terminated = outbound.yield(line) {
            throw TrailError(code: .hostTransportUnavailable, message: "The resident guest helper is gone.")
        }
    }

    func nextLine() async throws -> String? {
        try await lines.next()
    }

    func events() -> AsyncStream<String> {
        eventLines.stream()
    }

    /// Closes the tool's input (it exits on end of input) and gives it a moment to go on its own
    /// before the teardown signals it.
    func terminate() async {
        outbound.finish()
        let task = self.task
        let exited = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await task.value; return true }
            group.addTask {
                do {
                    try await Task.sleep(for: .milliseconds(300))
                } catch {
                    IOSSimulatorLog.runtime.debug("Resident guest helper exit wait was cancelled")
                }
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if !exited { task.cancel() }
        await task.value
    }
}

/// The tool's unsolicited event lines, broadcast to every listener of this process.
final class ResidentEventLines: Sendable {
    private struct State {
        var listeners: [UInt64: AsyncStream<String>.Continuation] = [:]
        var nextID: UInt64 = 0
        var ended = false
    }

    private let state = Mutex(State())

    /// A JSON object with a string `event`: what the tool prints unasked. Answers never carry it.
    static func isEvent(_ line: String) -> Bool {
        guard line.hasPrefix("{"), line.contains("\"event\""),
              let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return object["event"] is String
    }

    func stream() -> AsyncStream<String> {
        let (stream, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(16))
        let id: UInt64? = state.withLock { state in
            guard !state.ended else { return nil }
            state.nextID += 1
            state.listeners[state.nextID] = continuation
            return state.nextID
        }
        guard let id else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.listeners.removeValue(forKey: id) }
        }
        return stream
    }

    func yield(_ line: String) {
        let listeners = state.withLock { Array($0.listeners.values) }
        for listener in listeners { listener.yield(line) }
    }

    func finish() {
        let listeners = state.withLock { state -> [AsyncStream<String>.Continuation] in
            state.ended = true
            defer { state.listeners.removeAll() }
            return Array(state.listeners.values)
        }
        for listener in listeners { listener.finish() }
    }
}

/// Lines the tool printed, waiting for their one reader (the helper serializes requests).
final class ResidentLineBuffer: Sendable {
    private struct State {
        var lines: [String] = []
        var ended = false
        var failure: (any Error)?
        var waiter: CheckedContinuation<String?, any Error>?
    }

    private let state = Mutex(State())

    func push(_ line: String) {
        let waiter = state.withLock { state -> CheckedContinuation<String?, any Error>? in
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.lines.append(line)
            return nil
        }
        waiter?.resume(returning: line)
    }

    func finish(failure: (any Error)? = nil) {
        let waiter = state.withLock { state -> CheckedContinuation<String?, any Error>? in
            guard !state.ended else { return nil }
            state.ended = true
            state.failure = failure
            defer { state.waiter = nil }
            return state.waiter
        }
        if let failure { waiter?.resume(throwing: failure) } else { waiter?.resume(returning: nil) }
    }

    func next() async throws -> String? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready = state.withLock { state -> Result<String?, any Error>? in
                    if !state.lines.isEmpty { return .success(state.lines.removeFirst()) }
                    if state.ended { return state.failure.map { .failure($0) } ?? .success(nil) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    state.waiter = continuation
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            let waiter = state.withLock { state -> CheckedContinuation<String?, any Error>? in
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

}
