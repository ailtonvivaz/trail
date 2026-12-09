import Foundation
import Subprocess
import TrailRuntime

/// The byte-oriented host command used for a finite Android screen capture.
///
/// This is deliberately independent from `AndroidCommand`: `adb exec-out` emits a PNG, so
/// converting stdout through `String` would corrupt valid image bytes (including NUL and CRLF).
public struct AndroidScreenshotCommand: Sendable, Hashable {
    public let executable: String
    public let arguments: [String]
    public let standardOutputLimitBytes: Int
    public let standardErrorLimitBytes: Int

    public init(
        executable: String,
        arguments: [String],
        standardOutputLimitBytes: Int,
        standardErrorLimitBytes: Int
    ) {
        self.executable = executable
        self.arguments = arguments
        self.standardOutputLimitBytes = standardOutputLimitBytes
        self.standardErrorLimitBytes = standardErrorLimitBytes
    }
}

public enum AndroidScreenshotCommandTermination: Sendable, Hashable {
    case exited(Int32)
    case signaled(Int32)

    public var succeeded: Bool {
        if case .exited(0) = self { return true }
        return false
    }

    package var diagnosticValue: String {
        switch self {
        case let .exited(status): "exited:\(status)"
        case let .signaled(signal): "signaled:\(signal)"
        }
    }
}

/// Raw command result. Both streams remain binary data for the whole capture path.
public struct AndroidScreenshotCommandResult: Sendable, Hashable {
    public let termination: AndroidScreenshotCommandTermination
    public let standardOutput: Data
    public let standardError: Data
    public let standardOutputTruncated: Bool
    public let standardErrorTruncated: Bool

    public init(
        termination: AndroidScreenshotCommandTermination,
        standardOutput: Data,
        standardError: Data,
        standardOutputTruncated: Bool = false,
        standardErrorTruncated: Bool = false
    ) {
        self.termination = termination
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.standardOutputTruncated = standardOutputTruncated
        self.standardErrorTruncated = standardErrorTruncated
    }
}

/// Failures surfaced by the byte-oriented command seam before Runtime error mapping.
public enum AndroidScreenshotCommandExecutionError: Error, Sendable, Hashable {
    case invalidOutputLimit
    case timedOut
    case outputLimitExceeded
    case subprocessFailed
}

/// Injectable seam for screenshot process execution. Implementations must preserve both streams
/// as bytes and must fail rather than return a truncated stdout payload.
public protocol AndroidScreenshotCommandExecuting: Sendable {
    func run(
        _ command: AndroidScreenshotCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidScreenshotCommandResult
}

/// Production executor for finite ADB commands. `Subprocess.DataOutput` throws when either
/// bounded stream would exceed its limit, so no partial output can be accepted.
public struct AndroidSubprocessScreenshotCommandExecutor: AndroidScreenshotCommandExecuting {
    public init() {}

    public func run(
        _ command: AndroidScreenshotCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidScreenshotCommandResult {
        guard command.standardOutputLimitBytes > 0,
              command.standardErrorLimitBytes > 0
        else {
            throw AndroidScreenshotCommandExecutionError.invalidOutputLimit
        }
        guard timeoutNanoseconds > 0 else {
            throw AndroidScreenshotCommandExecutionError.timedOut
        }

        return try await withThrowingTaskGroup(of: AndroidScreenshotCommandResult.self) { group in
            group.addTask {
                try Task.checkCancellation()
                return try await Self.execute(command)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                try Task.checkCancellation()
                throw AndroidScreenshotCommandExecutionError.timedOut
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw CancellationError()
            }
            return result
        }
    }

    private static func execute(
        _ command: AndroidScreenshotCommand
    ) async throws -> AndroidScreenshotCommandResult {
        try await SpawnLedger.shared.measure(
            executable: command.executable,
            arguments: command.arguments
        ) {
            try await spawn(command)
        }
    }

    private static func spawn(
        _ command: AndroidScreenshotCommand
    ) async throws -> AndroidScreenshotCommandResult {
        do {
            let record = try await Subprocess.run(
                .name(command.executable),
                arguments: Arguments(command.arguments),
                output: .data(limit: command.standardOutputLimitBytes),
                error: .data(limit: command.standardErrorLimitBytes)
            )
            let termination: AndroidScreenshotCommandTermination
            switch record.terminationStatus {
            case let .exited(status):
                termination = .exited(status)
            case let .signaled(signal):
                termination = .signaled(signal)
            }
            return AndroidScreenshotCommandResult(
                termination: termination,
                standardOutput: record.standardOutput,
                standardError: record.standardError
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as SubprocessError where error.code == .outputLimitExceeded {
            throw AndroidScreenshotCommandExecutionError.outputLimitExceeded
        } catch {
            throw AndroidScreenshotCommandExecutionError.subprocessFailed
        }
    }
}

public enum AndroidScreenshotCaptureLimits {
    /// Diagnostics are bounded separately from the image payload and remain binary.
    public static let maximumStandardErrorBytes = 256 * 1_024
}
