import Foundation
import Synchronization
import Testing
import TrailIOSSimulator
import TrailRuntime
@testable import TrailIOSDeviceTools

/// Records the host commands and answers what the test scripted: the `tar` unpack, then the `log show` tail.
private final class ScriptedHostExecutor: SimulatorCommandExecuting, Sendable {
    private struct State {
        var unpack = SimulatorCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
        var tail = SimulatorTailLineResult(
            termination: .exited(0), retainedLines: [], standardError: "", discardedLineCount: 0
        )
        var runs: [SimulatorCommand] = []
        var tails: [SimulatorCommand] = []
    }

    private let state = Mutex(State())

    func script(
        unpack: SimulatorCommandResult? = nil,
        tail: SimulatorTailLineResult? = nil
    ) {
        state.withLock { state in
            if let unpack { state.unpack = unpack }
            if let tail { state.tail = tail }
        }
    }

    var runs: [SimulatorCommand] { state.withLock { $0.runs } }
    var tails: [SimulatorCommand] { state.withLock { $0.tails } }

    func run(_ command: SimulatorCommand, timeoutNanoseconds: UInt64) async throws -> SimulatorCommandResult {
        state.withLock { state in
            state.runs.append(command)
            return state.unpack
        }
    }

    func runTailLines(
        _ command: SimulatorCommand,
        maxLines: Int,
        maxLineBytes: Int,
        stderrLimitBytes: Int,
        timeoutNanoseconds: UInt64
    ) async throws -> SimulatorTailLineResult {
        state.withLock { state in
            state.tails.append(command)
            return state.tail
        }
    }

    func start(_ command: SimulatorCommand) -> any SimulatorRunningCommand {
        fatalError("The archive reader never starts a long-running command.")
    }
}

@Suite("Host log archive reader")
struct HostLogArchiveReaderTests {
    private func read(
        _ reader: HostLogArchiveReader,
        processID: UInt32? = nil
    ) async throws -> IOSDeviceLogArchiveLines {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-reader-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        return try await reader.readLines(
            archiveTar: work.appendingPathComponent("a.tar"),
            workDirectory: work,
            processID: processID,
            maxLines: 100,
            maxLineBytes: 1_024,
            standardErrorLimitBytes: 1_024,
            timeoutNanoseconds: 1_000_000_000
        )
    }

    @Test("Unpacks the tar into a .logarchive and reads it with log show as ndjson")
    func unpacksThenReads() async throws {
        let executor = ScriptedHostExecutor()
        executor.script(tail: SimulatorTailLineResult(
            termination: .exited(0),
            retainedLines: ["{\"eventMessage\":\"a\"}"],
            standardError: "",
            discardedLineCount: 3
        ))
        let lines = try await read(HostLogArchiveReader(executor: executor))
        #expect(lines.retainedLines == ["{\"eventMessage\":\"a\"}"])
        #expect(lines.discardedLineCount == 3)

        let unpack = try #require(executor.runs.first)
        #expect(unpack.executable == "/usr/bin/tar")
        #expect(unpack.arguments.prefix(1) == ["-xf"])
        #expect(unpack.arguments.last?.hasSuffix("device.logarchive") == true)

        let show = try #require(executor.tails.first)
        #expect(show.executable == "/usr/bin/log")
        #expect(Array(show.arguments.prefix(2)) == ["show", "--archive"])
        #expect(show.arguments.contains("ndjson"))
        #expect(!show.arguments.contains("--predicate"))
    }

    @Test("An application read adds the exact pid predicate")
    func appliesThePidPredicate() async throws {
        let executor = ScriptedHostExecutor()
        _ = try await read(HostLogArchiveReader(executor: executor), processID: 412)
        let arguments = try #require(executor.tails.first?.arguments)
        let index = try #require(arguments.firstIndex(of: "--predicate"))
        #expect(arguments[index + 1] == "processID == 412")
    }

    @Test("A failed unpack or read is a host failure, not an empty result")
    func failuresAreErrors() async throws {
        let unpackFails = ScriptedHostExecutor()
        unpackFails.script(unpack: SimulatorCommandResult(
            termination: .exited(1), standardOutput: "", standardError: "tar: Unrecognized archive format"
        ))
        await #expect(throws: TrailError.self) {
            _ = try await read(HostLogArchiveReader(executor: unpackFails))
        }
        #expect(unpackFails.tails.isEmpty)

        let readFails = ScriptedHostExecutor()
        readFails.script(tail: SimulatorTailLineResult(
            termination: .exited(1), retainedLines: [], standardError: "log: bad archive", discardedLineCount: 0
        ))
        do {
            _ = try await read(HostLogArchiveReader(executor: readFails))
            Issue.record("Expected a failure")
        } catch let error as TrailError {
            #expect(error.code == .hostTransportUnavailable)
        }
    }
}
