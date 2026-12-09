import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("Simulator command tail lines")
struct CommandExecutorTests {
    @Test("Clipboard stdin reaches the subprocess byte-for-byte and closes deterministically")
    func clipboardStandardInput() async throws {
        let sample = "olá 日本 🎉\nlinha 2"
        let result = try await SubprocessCommandExecutor().run(
            SimulatorCommand(
                executable: "/bin/cat",
                arguments: [],
                standardInput: Data(sample.utf8),
                outputLimitBytes: 64 * 1_024
            ),
            timeoutNanoseconds: 2_000_000_000
        )

        #expect(result.termination == .exited(0))
        #expect(result.standardOutput == sample)
        #expect(result.standardError.isEmpty)
    }

    @Test("The streaming executor enforces aggregate tail bytes, caps stderr, and returns nonzero exits")
    func streamsBoundedTailAndStandardError() async throws {
        let result = try await SubprocessCommandExecutor().runTailLines(
            SimulatorCommand(
                executable: "/bin/sh",
                arguments: [
                    "-c",
                    "printf 'one\\ntwo\\nthree\\nfour\\n'; printf 'stderr-data' >&2; exit 7",
                ],
                outputLimitBytes: 9
            ),
            maxLines: 4,
            maxLineBytes: 32,
            stderrLimitBytes: 6,
            timeoutNanoseconds: 5_000_000_000
        )

        #expect(result.termination == .exited(7))
        #expect(result.retainedLines == ["three", "four"])
        #expect(result.standardError == "stderr")
        #expect(result.discardedLineCount == 2)
    }

    @Test("The streaming executor drops oversized complete lines without retaining partial data")
    func dropsOversizedLines() async throws {
        let result = try await SubprocessCommandExecutor().runTailLines(
            SimulatorCommand(
                executable: "/bin/sh",
                arguments: ["-c", "printf 'small\\n123456\\nfinal\\n'"]
            ),
            maxLines: 4,
            maxLineBytes: 5,
            stderrLimitBytes: 64,
            timeoutNanoseconds: 5_000_000_000
        )

        #expect(result.termination == .exited(0))
        #expect(result.retainedLines == ["small", "final"])
        #expect(result.discardedLineCount == 1)
    }

    @Test("The protocol default evicts oldest retained lines to fit the aggregate byte budget")
    func protocolDefaultEvictsForAggregateByteBudget() async throws {
        let executor = StaticCommandExecutor(
            result: SimulatorCommandResult(
                termination: .exited(0),
                standardOutput: "one\ntwo\nthree\nfour\n",
                standardError: ""
            )
        )

        let result = try await executor.runTailLines(
            SimulatorCommand(executable: "fixture", arguments: [], outputLimitBytes: 9),
            maxLines: 4,
            maxLineBytes: 64,
            stderrLimitBytes: 64,
            timeoutNanoseconds: 1
        )

        #expect(result.retainedLines == ["three", "four"])
        #expect(result.discardedLineCount == 2)
    }

    @Test("A line exceeding only the aggregate byte budget is dropped once")
    func dropsLineExceedingAggregateByteBudget() async throws {
        let executor = StaticCommandExecutor(
            result: SimulatorCommandResult(
                termination: .exited(0),
                standardOutput: "oversized\nok\n",
                standardError: ""
            )
        )

        let result = try await executor.runTailLines(
            SimulatorCommand(executable: "fixture", arguments: [], outputLimitBytes: 2),
            maxLines: 4,
            maxLineBytes: 64,
            stderrLimitBytes: 64,
            timeoutNanoseconds: 1
        )

        #expect(result.retainedLines == ["ok"])
        #expect(result.discardedLineCount == 1)
    }

    @Test("The protocol default preserves bounded tail semantics for simple fakes")
    func protocolDefaultUsesFiniteCommandResult() async throws {
        let executor = StaticCommandExecutor(
            result: SimulatorCommandResult(
                termination: .exited(9),
                standardOutput: "first\nsecond\nthird\n",
                standardError: "abcdef"
            )
        )

        let result = try await executor.runTailLines(
            SimulatorCommand(executable: "fixture", arguments: []),
            maxLines: 2,
            maxLineBytes: 64,
            stderrLimitBytes: 3,
            timeoutNanoseconds: 1
        )

        #expect(result.termination == .exited(9))
        #expect(result.retainedLines == ["second", "third"])
        #expect(result.standardError == "abc")
        #expect(result.discardedLineCount == 1)
    }

    @Test("Tail bounds reject zero before a command is started")
    func rejectsNonpositiveBounds() async {
        let executor = StaticCommandExecutor(
            result: SimulatorCommandResult(
                termination: .exited(0),
                standardOutput: "",
                standardError: ""
            )
        )
        let command = SimulatorCommand(executable: "fixture", arguments: [])

        await assertInvalidArgument {
            _ = try await executor.runTailLines(
                command,
                maxLines: 0,
                maxLineBytes: 1,
                stderrLimitBytes: 1,
                timeoutNanoseconds: 1
            )
        }
        await assertInvalidArgument {
            _ = try await executor.runTailLines(
                command,
                maxLines: 1,
                maxLineBytes: 0,
                stderrLimitBytes: 1,
                timeoutNanoseconds: 1
            )
        }
        await assertInvalidArgument {
            _ = try await executor.runTailLines(
                command,
                maxLines: 1,
                maxLineBytes: 1,
                stderrLimitBytes: 0,
                timeoutNanoseconds: 1
            )
        }
        await assertInvalidArgument {
            _ = try await executor.runTailLines(
                command,
                maxLines: 1,
                maxLineBytes: 1,
                stderrLimitBytes: 1,
                timeoutNanoseconds: 0
            )
        }
        await assertInvalidArgument {
            _ = try await executor.runTailLines(
                SimulatorCommand(executable: "fixture", arguments: [], outputLimitBytes: 0),
                maxLines: 1,
                maxLineBytes: 1,
                stderrLimitBytes: 1,
                timeoutNanoseconds: 1
            )
        }
    }

    private func assertInvalidArgument(
        _ operation: @escaping @Sendable () async throws -> Void
    ) async {
        do {
            try await operation()
            Issue.record("Expected invalid tail bounds to fail")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
        } catch {
            Issue.record("Expected TrailError.invalidArgument, got \(error)")
        }
    }
}

private struct StaticCommandExecutor: SimulatorCommandExecuting {
    let result: SimulatorCommandResult

    func run(
        _: SimulatorCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> SimulatorCommandResult {
        result
    }

    func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        preconditionFailure("The static command executor does not start processes")
    }
}
