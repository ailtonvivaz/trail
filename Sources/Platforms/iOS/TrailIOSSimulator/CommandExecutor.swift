import Foundation
import Subprocess
import TrailRuntime

public struct SimulatorCommand: Sendable, Hashable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    public let standardInput: Data?
    public let outputLimitBytes: Int

    public init(
        executable: String,
        arguments: [String],
        environment: [String: String] = [:],
        standardInput: Data? = nil,
        outputLimitBytes: Int = 16 * 1_024 * 1_024
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.standardInput = standardInput
        self.outputLimitBytes = outputLimitBytes
    }
}

extension SimulatorCommand {
    private static let leadingArgumentLimit = 3
    private static let leadingArgumentByteLimit = 64

    /// The leading arguments that name what the command does, such as `simctl boot <udid>`, for
    /// a timeout error. It stops at the first argument that is not a plain word, so a URL, a
    /// path, a flag value or any secret passed later in the line never reaches an error.
    var leadingArgumentsForDiagnostics: String {
        var words: [String] = []
        for argument in arguments.prefix(Self.leadingArgumentLimit) {
            guard argument.utf8.count <= Self.leadingArgumentByteLimit,
                  !argument.isEmpty,
                  argument.utf8.allSatisfy(Self.isPlainWordByte)
            else { break }
            words.append(argument)
        }
        return words.joined(separator: " ")
    }

    var diagnosticDetails: [TrailErrorDetail] {
        var details = [TrailErrorDetail(key: "executable", value: executable)]
        let leading = leadingArgumentsForDiagnostics
        if !leading.isEmpty {
            details.append(.init(key: "arguments", value: leading))
        }
        return details
    }

    private static func isPlainWordByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-"):
            return true
        default:
            return false
        }
    }
}

public enum SimulatorCommandTermination: Sendable, Hashable {
    case exited(Int32)
    case signaled(Int32)

    public var succeeded: Bool {
        if case .exited(0) = self { return true }
        return false
    }
}

public struct SimulatorCommandResult: Sendable, Hashable {
    public let termination: SimulatorCommandTermination
    public let standardOutput: String
    public let standardError: String

    public init(
        termination: SimulatorCommandTermination,
        standardOutput: String,
        standardError: String
    ) {
        self.termination = termination
        self.standardOutput = standardOutput
        self.standardError = standardError
    }
}

/// A bounded tail of line-oriented standard output from a Simulator command.
///
/// `retainedLines` is ordered from oldest to newest. `discardedLineCount` combines lines
/// evicted from either tail bound with lines that exceeded `maxLineBytes` while being read.
/// Standard error is retained as a UTF-8-decoded prefix limited by the caller.
public struct SimulatorTailLineResult: Sendable, Hashable {
    public let termination: SimulatorCommandTermination
    public let retainedLines: [String]
    public let standardError: String
    public let discardedLineCount: Int

    public init(
        termination: SimulatorCommandTermination,
        retainedLines: [String],
        standardError: String,
        discardedLineCount: Int
    ) {
        self.termination = termination
        self.retainedLines = retainedLines
        self.standardError = standardError
        self.discardedLineCount = discardedLineCount
    }
}

public protocol SimulatorCommandExecuting: Sendable {
    func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> SimulatorCommandResult

    /// Runs a command while retaining only the newest complete standard-output lines.
    ///
    /// Implementations must return a nonzero process termination as data. Startup failures,
    /// cancellation, and deadline expiry remain errors.
    func runTailLines(
        _ command: SimulatorCommand,
        maxLines: Int,
        maxLineBytes: Int,
        stderrLimitBytes: Int,
        timeoutNanoseconds: UInt64
    ) async throws -> SimulatorTailLineResult

    func start(_ command: SimulatorCommand) -> any SimulatorRunningCommand
}

public extension SimulatorCommandExecuting {
    /// Compatibility implementation for narrow fakes and adapters that only need the existing
    /// finite command primitive. `SubprocessCommandExecutor` overrides this with a streaming
    /// implementation so production stdout is never accumulated.
    func runTailLines(
        _ command: SimulatorCommand,
        maxLines: Int,
        maxLineBytes: Int,
        stderrLimitBytes: Int,
        timeoutNanoseconds: UInt64
    ) async throws -> SimulatorTailLineResult {
        try validateTailLineBounds(
            maxLines: maxLines,
            maxLineBytes: maxLineBytes,
            stderrLimitBytes: stderrLimitBytes,
            outputLimitBytes: command.outputLimitBytes,
            timeoutNanoseconds: timeoutNanoseconds
        )

        let result = try await run(command, timeoutNanoseconds: timeoutNanoseconds)
        var tail = BoundedTailLineCollector(
            maximumLines: maxLines,
            maximumLineBytes: maxLineBytes,
            maximumRetainedBytes: command.outputLimitBytes
        )
        tail.consume(result.standardOutput.utf8)
        tail.finish()

        var standardError = BoundedUTF8Collector(maximumBytes: stderrLimitBytes)
        standardError.consume(result.standardError.utf8)

        return SimulatorTailLineResult(
            termination: result.termination,
            retainedLines: tail.retainedLines,
            standardError: standardError.string,
            discardedLineCount: tail.discardedLineCount
        )
    }
}

public protocol SimulatorRunningCommand: Sendable {
    func wait() async throws -> SimulatorCommandResult

    @discardableResult
    func terminate() async -> SimulatorCommandResult?
}

public struct SubprocessCommandExecutor: SimulatorCommandExecuting {
    public init() {}

    public func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> SimulatorCommandResult {
        try await withTrailTimeout(
            nanoseconds: timeoutNanoseconds,
            operation: "subprocess",
            details: command.diagnosticDetails
        ) {
            try await Self.execute(command)
        }
    }

    public func runTailLines(
        _ command: SimulatorCommand,
        maxLines: Int,
        maxLineBytes: Int,
        stderrLimitBytes: Int,
        timeoutNanoseconds: UInt64
    ) async throws -> SimulatorTailLineResult {
        try validateTailLineBounds(
            maxLines: maxLines,
            maxLineBytes: maxLineBytes,
            stderrLimitBytes: stderrLimitBytes,
            outputLimitBytes: command.outputLimitBytes,
            timeoutNanoseconds: timeoutNanoseconds
        )

        return try await withTrailTimeout(
            nanoseconds: timeoutNanoseconds,
            operation: "subprocess-tail-lines",
            details: command.diagnosticDetails
        ) {
            try await Self.executeTailLines(
                command,
                maxLines: maxLines,
                maxLineBytes: maxLineBytes,
                maximumRetainedBytes: command.outputLimitBytes,
                stderrLimitBytes: stderrLimitBytes
            )
        }
    }

    public func start(_ command: SimulatorCommand) -> any SimulatorRunningCommand {
        let completion = RunningSimulatorCommandCompletion()
        let task = Task {
            let result: Result<SimulatorCommandResult, TrailError>
            do {
                result = .success(try await Self.execute(command))
            } catch is CancellationError {
                result = .failure(
                    TrailError(
                        code: .cancelled,
                        message: "The subprocess was cancelled.",
                        details: command.diagnosticDetails
                    )
                )
            } catch let error as TrailError {
                result = .failure(error)
            } catch {
                result = .failure(
                    TrailError(
                        code: .internal,
                        message: "The subprocess could not be executed.",
                        details: command.diagnosticDetails
                    )
                )
            }
            await completion.finish(result)
        }
        return RunningSimulatorCommand(
            command: command,
            task: task,
            completion: completion
        )
    }

    private static func execute(_ command: SimulatorCommand) async throws
        -> SimulatorCommandResult
    {
        try await SpawnLedger.shared.measure(
            executable: command.executable,
            arguments: command.arguments
        ) {
            try await spawn(command)
        }
    }

    private static func spawn(_ command: SimulatorCommand) async throws
        -> SimulatorCommandResult
    {
        if let standardInput = command.standardInput {
            let outcome = try await Subprocess.run(
                .name(command.executable),
                arguments: Arguments(command.arguments),
                environment: try environment(for: command),
                platformOptions: platformOptions()
            ) { _, inputWriter, standardOutput, standardError in
                async let output = captureBoundedString(
                    from: standardOutput,
                    maximumBytes: command.outputLimitBytes
                )
                async let error = captureBoundedString(
                    from: standardError,
                    maximumBytes: command.outputLimitBytes
                )
                // As `[UInt8]`, never `Data`: swift-subprocess's Dispatch path wraps the bytes in
                // `DispatchData(bytesNoCopy:)` from inside `Data.withUnsafeBytes` and writes after
                // the closure returns. A small `Data` (≤14 bytes) is stored inline, so that pointer
                // is gone by then and the child read garbage (measured: `clipboard
                // write "ABC-ç"` left `\u{1}\0\0\0\0\0` on the simulator). An array's storage is
                // on the heap and outlives the write.
                _ = try await inputWriter.write(Array(standardInput))
                try await inputWriter.finish()
                return try await (output, error)
            }
            let termination: SimulatorCommandTermination
            switch outcome.terminationStatus {
            case let .exited(code):
                termination = .exited(code)
            case let .signaled(signal):
                termination = .signaled(signal)
            }
            return SimulatorCommandResult(
                termination: termination,
                standardOutput: outcome.value.0,
                standardError: outcome.value.1
            )
        }
        let record = try await Subprocess.run(
            .name(command.executable),
            arguments: Arguments(command.arguments),
            environment: try environment(for: command),
            platformOptions: platformOptions(),
            output: .string(limit: command.outputLimitBytes),
            error: .string(limit: command.outputLimitBytes)
        )
        let termination: SimulatorCommandTermination
        switch record.terminationStatus {
        case let .exited(code):
            termination = .exited(code)
        case let .signaled(signal):
            termination = .signaled(signal)
        }
        return SimulatorCommandResult(
            termination: termination,
            standardOutput: record.standardOutput ?? "",
            standardError: record.standardError ?? ""
        )
    }

    private static func executeTailLines(
        _ command: SimulatorCommand,
        maxLines: Int,
        maxLineBytes: Int,
        maximumRetainedBytes: Int,
        stderrLimitBytes: Int
    ) async throws -> SimulatorTailLineResult {
        try await SpawnLedger.shared.measure(
            executable: command.executable,
            arguments: command.arguments
        ) {
            try await spawnTailLines(
                command,
                maxLines: maxLines,
                maxLineBytes: maxLineBytes,
                maximumRetainedBytes: maximumRetainedBytes,
                stderrLimitBytes: stderrLimitBytes
            )
        }
    }

    private static func spawnTailLines(
        _ command: SimulatorCommand,
        maxLines: Int,
        maxLineBytes: Int,
        maximumRetainedBytes: Int,
        stderrLimitBytes: Int
    ) async throws -> SimulatorTailLineResult {
        let outcome = try await Subprocess.run(
            .name(command.executable),
            arguments: Arguments(command.arguments),
            environment: try environment(for: command),
            platformOptions: platformOptions(),
            preferredBufferSize: tailReadBufferSize(
                maxLineBytes: maxLineBytes,
                maximumRetainedBytes: maximumRetainedBytes
            )
        ) { _, standardInput, standardOutput, standardError in
            // Explicitly close stdin before draining either output stream. `log show` does not
            // need input, and a closed pipe prevents a child that probes stdin from waiting on us.
            try await standardInput.finish()

            async let tail = captureTailLines(
                from: standardOutput,
                maximumLines: maxLines,
                maximumLineBytes: maxLineBytes,
                maximumRetainedBytes: maximumRetainedBytes
            )
            async let standardError = captureStandardError(
                from: standardError,
                maximumBytes: stderrLimitBytes
            )
            return try await (tail, standardError)
        }

        let termination: SimulatorCommandTermination
        switch outcome.terminationStatus {
        case let .exited(code):
            termination = .exited(code)
        case let .signaled(signal):
            termination = .signaled(signal)
        }

        return SimulatorTailLineResult(
            termination: termination,
            retainedLines: outcome.value.0.retainedLines,
            standardError: outcome.value.1,
            discardedLineCount: outcome.value.0.discardedLineCount
        )
    }

    private static func environment(for command: SimulatorCommand) throws -> Environment {
        var environmentOverrides: [Environment.Key: String?] = [:]
        for (name, value) in command.environment {
            guard let key = Environment.Key(rawValue: name) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A subprocess environment key is invalid.",
                    details: [.init(key: "environmentKey", value: name)]
                )
            }
            environmentOverrides[key] = value
        }
        return Environment.inherit.updating(environmentOverrides)
    }

    private static func platformOptions() -> PlatformOptions {
        var options = PlatformOptions()
        options.processGroupID = 0
        options.teardownSequence = [
            .send(signal: .interrupt, allowedDurationToNextStep: .seconds(2)),
            .gracefulShutDown(allowedDurationToNextStep: .seconds(5)),
        ]
        return options
    }

    private static func tailReadBufferSize(
        maxLineBytes: Int,
        maximumRetainedBytes: Int
    ) -> Int {
        min(maxLineBytes, maximumRetainedBytes, 64 * 1_024)
    }

    private static func captureTailLines(
        from standardOutput: AsyncBufferSequence,
        maximumLines: Int,
        maximumLineBytes: Int,
        maximumRetainedBytes: Int
    ) async throws -> BoundedTailLineCapture {
        var collector = BoundedTailLineCollector(
            maximumLines: maximumLines,
            maximumLineBytes: maximumLineBytes,
            maximumRetainedBytes: maximumRetainedBytes
        )
        for try await buffer in standardOutput {
            try Task.checkCancellation()
            buffer.withUnsafeBytes { bytes in
                collector.consume(bytes.bindMemory(to: UInt8.self))
            }
        }
        collector.finish()
        return BoundedTailLineCapture(
            retainedLines: collector.retainedLines,
            discardedLineCount: collector.discardedLineCount
        )
    }

    private static func captureStandardError(
        from standardError: AsyncBufferSequence,
        maximumBytes: Int
    ) async throws -> String {
        var collector = BoundedUTF8Collector(maximumBytes: maximumBytes)
        for try await buffer in standardError {
            try Task.checkCancellation()
            buffer.withUnsafeBytes { bytes in
                collector.consume(bytes.bindMemory(to: UInt8.self))
            }
        }
        return collector.string
    }

    private static func captureBoundedString(
        from sequence: AsyncBufferSequence,
        maximumBytes: Int
    ) async throws -> String {
        var collector = BoundedUTF8Collector(maximumBytes: maximumBytes)
        for try await buffer in sequence {
            try Task.checkCancellation()
            buffer.withUnsafeBytes { bytes in
                collector.consume(bytes.bindMemory(to: UInt8.self))
            }
        }
        return collector.string
    }
}

private func validateTailLineBounds(
    maxLines: Int,
    maxLineBytes: Int,
    stderrLimitBytes: Int,
    outputLimitBytes: Int,
    timeoutNanoseconds: UInt64
) throws {
    guard maxLines > 0 else {
        throw TrailError(
            code: .invalidArgument,
            message: "The maximum number of retained subprocess lines must be positive.",
            details: [.init(key: "field", value: "maxLines")]
        )
    }
    guard maxLineBytes > 0 else {
        throw TrailError(
            code: .invalidArgument,
            message: "The maximum subprocess line size must be positive.",
            details: [.init(key: "field", value: "maxLineBytes")]
        )
    }
    guard stderrLimitBytes > 0 else {
        throw TrailError(
            code: .invalidArgument,
            message: "The subprocess standard-error limit must be positive.",
            details: [.init(key: "field", value: "stderrLimitBytes")]
        )
    }
    guard outputLimitBytes > 0 else {
        throw TrailError(
            code: .invalidArgument,
            message: "The subprocess output limit must be positive.",
            details: [.init(key: "field", value: "outputLimitBytes")]
        )
    }
    guard timeoutNanoseconds > 0 else {
        throw TrailError(
            code: .invalidArgument,
            message: "The subprocess deadline must be positive.",
            details: [.init(key: "field", value: "timeoutNanoseconds")]
        )
    }
}

private struct BoundedTailLineCapture: Sendable {
    let retainedLines: [String]
    let discardedLineCount: Int
}

/// Keeps a fixed-size ring of completed UTF-8 lines without accumulating the whole stream.
private struct BoundedTailLineCollector {
    private let maximumLineBytes: Int
    private let maximumRetainedBytes: Int
    private var slots: [RetainedTailLine?]
    private var oldestIndex = 0
    private var nextInsertionIndex = 0
    private var retainedLineCount = 0
    private var retainedByteCount = 0
    private var currentLineBytes: [UInt8] = []
    private var hasCurrentLineContent = false
    private var discardingCurrentLine = false

    private(set) var discardedLineCount = 0

    init(
        maximumLines: Int,
        maximumLineBytes: Int,
        maximumRetainedBytes: Int
    ) {
        self.maximumLineBytes = maximumLineBytes
        self.maximumRetainedBytes = maximumRetainedBytes
        slots = Array(repeating: nil, count: maximumLines)
        currentLineBytes.reserveCapacity(
            min(maximumLineBytes, maximumRetainedBytes, 64 * 1_024)
        )
    }

    var retainedLines: [String] {
        guard retainedLineCount > 0 else { return [] }
        return (0..<retainedLineCount).map { offset in
            slots[(oldestIndex + offset) % slots.count]!.text
        }
    }

    mutating func consume<S: Sequence>(_ bytes: S) where S.Element == UInt8 {
        for byte in bytes {
            if byte == 0x0A {
                finishCurrentLine()
                continue
            }

            hasCurrentLineContent = true
            guard !discardingCurrentLine else { continue }
            guard currentLineBytes.count < min(maximumLineBytes, maximumRetainedBytes) else {
                discardingCurrentLine = true
                currentLineBytes.removeAll(keepingCapacity: true)
                continue
            }
            currentLineBytes.append(byte)
        }
    }

    mutating func finish() {
        guard hasCurrentLineContent || discardingCurrentLine else { return }
        finishCurrentLine()
    }

    private mutating func finishCurrentLine() {
        defer {
            currentLineBytes.removeAll(keepingCapacity: true)
            hasCurrentLineContent = false
            discardingCurrentLine = false
        }

        if discardingCurrentLine {
            incrementDiscardedLineCount()
            return
        }

        let line = RetainedTailLine(text: String(decoding: currentLineBytes, as: UTF8.self))
        guard line.utf8ByteCount <= maximumLineBytes,
              line.utf8ByteCount <= maximumRetainedBytes
        else {
            incrementDiscardedLineCount()
            return
        }

        while retainedLineCount > 0,
              (retainedLineCount == slots.count
                || retainedByteCount > maximumRetainedBytes - line.utf8ByteCount)
        {
            evictOldestLine()
            incrementDiscardedLineCount()
        }

        slots[nextInsertionIndex] = line
        nextInsertionIndex = (nextInsertionIndex + 1) % slots.count
        retainedLineCount += 1
        retainedByteCount += line.utf8ByteCount
    }

    private mutating func evictOldestLine() {
        guard let line = slots[oldestIndex] else {
            preconditionFailure("The tail ring must contain every retained line.")
        }
        slots[oldestIndex] = nil
        retainedByteCount -= line.utf8ByteCount
        retainedLineCount -= 1
        oldestIndex = (oldestIndex + 1) % slots.count
    }

    private mutating func incrementDiscardedLineCount() {
        if discardedLineCount < .max {
            discardedLineCount += 1
        }
    }
}

private struct RetainedTailLine: Sendable {
    let text: String
    let utf8ByteCount: Int

    init(text: String) {
        self.text = text
        utf8ByteCount = text.utf8.count
    }
}

/// Retains a UTF-8 byte prefix while continuing to drain the underlying stream.
private struct BoundedUTF8Collector {
    private let maximumBytes: Int
    private var bytes: [UInt8] = []

    init(maximumBytes: Int) {
        self.maximumBytes = maximumBytes
        bytes.reserveCapacity(min(maximumBytes, 64 * 1_024))
    }

    var string: String {
        String(decoding: bytes, as: UTF8.self)
    }

    mutating func consume<S: Sequence>(_ input: S) where S.Element == UInt8 {
        guard bytes.count < maximumBytes else { return }
        let remaining = maximumBytes - bytes.count
        bytes.append(contentsOf: input.prefix(remaining))
    }
}

public actor RunningSimulatorCommand: SimulatorRunningCommand {
    private let command: SimulatorCommand
    private let task: Task<Void, Never>
    private let completion: RunningSimulatorCommandCompletion
    private var terminalResult: Result<SimulatorCommandResult, TrailError>?

    fileprivate init(
        command: SimulatorCommand,
        task: Task<Void, Never>,
        completion: RunningSimulatorCommandCompletion
    ) {
        self.command = command
        self.task = task
        self.completion = completion
    }

    public func wait() async throws -> SimulatorCommandResult {
        if let terminalResult {
            return try terminalResult.get()
        }
        let result = await completion.wait()
        terminalResult = result
        return try result.get()
    }

    @discardableResult
    public func terminate() async -> SimulatorCommandResult? {
        if let terminalResult {
            switch terminalResult {
            case let .success(result): return result
            case .failure: return nil
            }
        }
        task.cancel()
        let result = await completion.waitUntilTerminal()
        terminalResult = result
        switch result {
        case let .success(value): return value
        case .failure: return nil
        }
    }

}

private actor RunningSimulatorCommandCompletion {
    private var result: Result<SimulatorCommandResult, TrailError>?
    private var waiters: [UUID: CheckedContinuation<Result<SimulatorCommandResult, TrailError>, Never>]
        = [:]

    func finish(_ result: Result<SimulatorCommandResult, TrailError>) {
        guard self.result == nil else { return }
        self.result = result
        let pending = waiters.values
        waiters.removeAll()
        for waiter in pending {
            waiter.resume(returning: result)
        }
    }

    func wait() async -> Result<SimulatorCommandResult, TrailError> {
        if let result { return result }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            if Task.isCancelled {
                return .failure(Self.cancelledError())
            }
            return await withCheckedContinuation { continuation in
                if let result {
                    continuation.resume(returning: result)
                } else {
                    waiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
    }

    func waitUntilTerminal() async -> Result<SimulatorCommandResult, TrailError> {
        if let result { return result }
        return await withCheckedContinuation { continuation in
            if let result {
                continuation.resume(returning: result)
            } else {
                waiters[UUID()] = continuation
            }
        }
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let waiter = waiters.removeValue(forKey: waiterID) else { return }
        waiter.resume(returning: .failure(Self.cancelledError()))
    }

    private static func cancelledError() -> TrailError {
        TrailError(
            code: .cancelled,
            message: "Waiting for the subprocess was cancelled."
        )
    }
}
