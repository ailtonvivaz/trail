import Foundation
import TrailIOSSimulator
import TrailRuntime
import TrailTools

/// The newest raw `log show --style ndjson` lines of an archive, oldest first.
public struct IOSDeviceLogArchiveLines: Sendable, Hashable {
    public let retainedLines: [String]
    /// Lines evicted by the tail bound or over the line-size limit.
    public let discardedLineCount: Int

    public init(retainedLines: [String], discardedLineCount: Int = 0) {
        self.retainedLines = retainedLines
        self.discardedLineCount = discardedLineCount
    }
}

/// Turns the tar of a device log archive into `log show --style ndjson` lines, or into a `.logarchive`
/// directory (the explicit export): the host's `tar` and `log` are the only tools that know the format. A seam
/// so providers are tested without the host tools.
public protocol IOSDeviceLogArchiveReading: Sendable {
    /// Unpacks `archiveTar` into `archive`, a `.logarchive` directory it creates. Throws `TrailError`.
    func unpack(archiveTar: URL, into archive: URL, timeoutNanoseconds: UInt64) async throws

    /// Unpacks `archiveTar` under `workDirectory` and reads it. `processID` limits the read to one process.
    /// Throws `TrailError`.
    func readLines(
        archiveTar: URL,
        workDirectory: URL,
        processID: UInt32?,
        maxLines: Int,
        maxLineBytes: Int,
        standardErrorLimitBytes: Int,
        timeoutNanoseconds: UInt64
    ) async throws -> IOSDeviceLogArchiveLines
}

/// `tar` + `log show --archive`, through the generic subprocess executor.
public struct HostLogArchiveReader: IOSDeviceLogArchiveReading {
    private let executor: any SimulatorCommandExecuting
    private let tarPath: String
    private let logPath: String

    public init(
        executor: any SimulatorCommandExecuting = SubprocessCommandExecutor(),
        tarPath: String = "/usr/bin/tar",
        logPath: String = "/usr/bin/log"
    ) {
        self.executor = executor
        self.tarPath = tarPath
        self.logPath = logPath
    }

    public func readLines(
        archiveTar: URL,
        workDirectory: URL,
        processID: UInt32?,
        maxLines: Int,
        maxLineBytes: Int,
        standardErrorLimitBytes: Int,
        timeoutNanoseconds: UInt64
    ) async throws -> IOSDeviceLogArchiveLines {
        let archive = workDirectory.appendingPathComponent("device.logarchive", isDirectory: true)
        try await unpack(archiveTar: archiveTar, into: archive, timeoutNanoseconds: timeoutNanoseconds)

        var arguments = ["show", "--archive", archive.path, "--style", "ndjson", "--info", "--debug"]
        if let processID {
            arguments.append(contentsOf: ["--predicate", "processID == \(processID)"])
        }
        let tail = try await run(timeout: timeoutNanoseconds) {
            try await executor.runTailLines(
                SimulatorCommand(
                    executable: logPath,
                    arguments: arguments,
                    outputLimitBytes: LogBackfillLimits.maximumAggregateRawBytes
                ),
                maxLines: maxLines,
                maxLineBytes: maxLineBytes,
                stderrLimitBytes: standardErrorLimitBytes,
                timeoutNanoseconds: timeoutNanoseconds
            )
        }
        guard tail.termination.succeeded else {
            IOSDeviceToolsLog.logs.debug(
                "reading the device log archive failed",
                ["stderr": .private(tail.standardError)]
            )
            throw Self.hostFailure("Could not read the device log archive.")
        }
        if !tail.standardError.isEmpty {
            IOSDeviceToolsLog.logs.debug(
                "log show diagnostic on the device log archive",
                ["stderr": .private(tail.standardError)]
            )
        }
        return IOSDeviceLogArchiveLines(
            retainedLines: tail.retainedLines,
            discardedLineCount: tail.discardedLineCount
        )
    }

    public func unpack(archiveTar: URL, into archive: URL, timeoutNanoseconds: UInt64) async throws {
        do {
            try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        } catch {
            IOSDeviceToolsLog.logs.debug(
                "the log archive directory could not be created",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            throw Self.hostFailure("Could not prepare the device log archive.")
        }
        let unpack = try await run(timeout: timeoutNanoseconds) {
            try await executor.run(
                SimulatorCommand(
                    executable: tarPath,
                    arguments: ["-xf", archiveTar.path, "-C", archive.path],
                    outputLimitBytes: 64 * 1_024
                ),
                timeoutNanoseconds: timeoutNanoseconds
            )
        }
        guard unpack.termination.succeeded else {
            IOSDeviceToolsLog.logs.debug(
                "unpacking the device log archive failed",
                ["stderr": .private(unpack.standardError)]
            )
            throw Self.hostFailure("Could not unpack the device log archive.")
        }
    }

    /// Cancellation stays cancellation; a deadline stays a timeout; anything else is a host failure.
    private func run<Result: Sendable>(
        timeout: UInt64,
        _ body: () async throws -> Result
    ) async throws -> Result {
        do {
            return try await body()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError where error.code == .cancelled || error.code == .timeout {
            throw error
        } catch {
            IOSDeviceToolsLog.logs.debug(
                "a host command of the device log backfill failed",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            throw Self.hostFailure("Could not read the device log archive.")
        }
    }

    private static func hostFailure(_ message: String) -> TrailError {
        TrailError(code: .hostTransportUnavailable, message: message, retryable: true)
    }
}
