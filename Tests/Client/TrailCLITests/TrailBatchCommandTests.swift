import ArgumentParser
import Foundation
import Synchronization
import Testing
import TrailClient
import TrailToolCalls
@testable import TrailCommandLine

@Suite("trail batch and trail assert")
struct TrailBatchCommandTests {
    private static func result(_ verdict: TrailActionBatchVerdict, batchID: String) -> TrailActionBatchResult {
        TrailActionBatchResult(
            batchID: batchID,
            deviceID: "ios:one",
            verdict: verdict,
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            stoppedAt: verdict == .passed ? nil : 1,
            steps: [
                .init(index: 0, tool: "fill", summary: "fill @e3", verdict: .passed),
                .init(
                    index: 1, tool: "tap", summary: "tap \"Save\"",
                    verdict: verdict == .passed ? .passed : .failed,
                    code: verdict == .passed ? nil : "target_not_found"
                ),
            ]
        )
    }

    private static func file(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test("A file of steps runs as written, with --env winning over TRAIL_VAR_ and --confirm passed on")
    func runsFile() async throws {
        let url = try Self.file(#"{"steps": [{"fill": {"query": "@e3", "text": "${EMAIL}"}}, {"tap": {"query": "Save"}}]}"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let sent = Mutex<(String, [TrailActionBatchStep], [String: String], Bool)?>(nil)
        var operations = TrailCLIBatchOperations.unconfigured
        operations.run = { device, steps, secrets, batchID in
            sent.withLock { $0 = (device, steps, secrets, TrailCallConfirmation.isConfirmed) }
            return Self.result(.passed, batchID: batchID)
        }
        let printed = Mutex("")
        let environment = Self.environment(
            operations,
            variables: ["TRAIL_VAR_EMAIL": "grace@example.com"],
            output: { text in printed.withLock { $0 += text } }
        )

        try await TrailCommand.execute(
            arguments: ["batch", "run", url.path, "--device", "ios:one", "--env", "EMAIL=ada@example.com", "--confirm", "--json"],
            environment: environment
        )

        let (device, steps, secrets, confirmed) = try #require(sent.withLock { $0 })
        #expect(device == "ios:one")
        #expect(steps == [
            ["fill": .object(["query": .string("@e3"), "text": .string("${EMAIL}")])],
            ["tap": .object(["query": .string("Save")])],
        ])
        #expect(secrets == ["EMAIL": "ada@example.com"])
        #expect(confirmed)
        let envelope = try #require(
            JSONSerialization.jsonObject(with: Data(printed.withLock { $0 }.utf8)) as? [String: Any]
        )
        #expect(envelope["command"] as? String == "batch.run")
    }

    @Test("A failed step exits 2 after printing the lines")
    func failedExitCode() async throws {
        let url = try Self.file(#"[{"tap": {"query": "Save"}}]"#)
        defer { try? FileManager.default.removeItem(at: url) }
        var operations = TrailCLIBatchOperations.unconfigured
        operations.run = { _, _, _, batchID in Self.result(.failed, batchID: batchID) }
        let printed = Mutex("")
        let environment = Self.environment(operations, output: { text in printed.withLock { $0 += text } })

        await #expect(throws: ExitCode(2)) {
            try await TrailCommand.execute(arguments: ["batch", "run", url.path, "--device", "ios:one"], environment: environment)
        }
        #expect(printed.withLock { $0 }.contains("2. [failed] tap \"Save\" — target_not_found"))
    }

    @Test("Ctrl-C cancels the same batch on the daemon")
    func interruptCancels() async throws {
        let url = try Self.file(#"[{"tap": {"query": "Save"}}]"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let started = Mutex<String?>(nil)
        let cancelled = Mutex<String?>(nil)
        var operations = TrailCLIBatchOperations.unconfigured
        operations.run = { _, _, _, batchID in
            started.withLock { $0 = batchID }
            // Runs until the command cancels it.
            try await Task.sleep(for: .seconds(3_600))
            return Self.result(.passed, batchID: batchID)
        }
        operations.cancel = { batchID in
            cancelled.withLock { $0 = batchID }
            return Self.result(.cancelled, batchID: batchID)
        }
        let environment = Self.environment(operations, interrupt: {
            while started.withLock({ $0 }) == nil { await Task.yield() }
        })

        await #expect(throws: ExitCode(2)) {
            try await TrailCommand.execute(arguments: ["batch", "run", url.path, "--device", "ios:one"], environment: environment)
        }
        #expect(cancelled.withLock { $0 } == started.withLock { $0 })
    }

    @Test("Steps that are not a list of objects are refused before any call")
    func badFile() throws {
        #expect(throws: TrailClientError(
            code: .invalidArgument,
            message: #"Step 2 is not an object such as {"tap": {"query": "Save"}}."#,
            details: [.init(key: "step", value: "2")]
        )) {
            try BatchCommand.steps(from: Data(#"[{"go_home": {}}, "tap"]"#.utf8))
        }
    }

    @Test("trail assert element exits 2 when the condition does not hold")
    func assertion() async throws {
        let received = Mutex<ElementWaitCondition?>(nil)
        var operations = TrailCLIBatchOperations.unconfigured
        operations.assertElement = { _, _, condition, _, _ in
            received.withLock { $0 = condition }
            return TrailElementAssertion(
                passed: false,
                synchronization: try JSONDecoder().decode(SynchronizationResult.self, from: Data(#"""
                {"mode":"element","signal":"semantic","terminal":"timedOut","changed":false,"observationCount":3,
                 "timing":{"totalNanoseconds":5000000000}}
                """#.utf8))
            )
        }
        let environment = Self.environment(operations)

        await #expect(throws: ExitCode(2)) {
            try await TrailCommand.execute(
                arguments: ["assert", "element", "appears", "Welcome", "--device", "ios:one"],
                environment: environment
            )
        }
        #expect(received.withLock { $0 } == (try ElementWaitCondition(query: ElementQuery(value: "Welcome"), until: .appears)))
    }

    private static func environment(
        _ operations: TrailCLIBatchOperations,
        variables: [String: String] = [:],
        output: @escaping @Sendable (String) -> Void = { _ in },
        // No Ctrl-C: waits until the command cancels it.
        interrupt: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(3_600)) }
    ) -> TrailCommandEnvironment {
        let unused = TrailClientError(code: .internal, message: "Unexpected command.")
        return TrailCommandEnvironment(
            variables: variables,
            daemonStatus: { .stopped },
            ensureDaemon: { throw unused },
            shutdownDaemon: { throw unused },
            devices: { throw unused },
            sessions: { throw unused },
            probeSession: { _ in throw unused },
            openSessionHold: { _ in throw unused },
            batch: operations,
            waitForInterrupt: interrupt,
            writeStandardOutput: output,
            writeStandardError: { _ in }
        )
    }
}
