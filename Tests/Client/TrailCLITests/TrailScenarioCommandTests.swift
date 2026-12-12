import ArgumentParser
import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

struct TrailScenarioCommandTests {
    @Test("Only scenario run --confirm authorizes the start", arguments: [false, true])
    func confirmation(confirmed: Bool) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".trailscn")
        let source = "name: Example\napp: com.example.app\nsteps:\n  - clearData"
        try source.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let calls = Mutex<[Bool]>([])
        var operations = TrailCLIScenarioOperations.unconfigured
        operations.validate = { _, _ in
            #expect(!TrailCallConfirmation.isConfirmed)
            return try JSONDecoder().decode(TrailScenarioValidation.self, from: Data(#"""
            {"valid":true,"diagnostics":[],"summary":{"name":"Example","app":"com.example.app","steps":1,"variables":[]}}
            """#.utf8))
        }
        operations.start = { device, received, _, _ in
            #expect(received == source)
            #expect(device == "ios:one")
            calls.withLock { $0.append(TrailCallConfirmation.isConfirmed) }
            throw TrailClientError(code: .confirmationRequired, message: "Confirm data erasure.")
        }
        let arguments = ["scenario", "run", file.path, "--device", "ios:one"] + (confirmed ? ["--confirm"] : [])
        let environment = Self.environment(operations)
        await #expect(throws: ExitCode.failure) {
            try await TrailCommand.execute(arguments: arguments, environment: environment)
        }
        #expect(calls.withLock { $0 } == [confirmed])
    }

    private static func environment(_ operations: TrailCLIScenarioOperations) -> TrailCommandEnvironment {
        let unused = TrailClientError(code: .internal, message: "Unexpected command.")
        return TrailCommandEnvironment(
            variables: [:],
            daemonStatus: { .stopped },
            ensureDaemon: { throw unused },
            shutdownDaemon: { throw unused },
            devices: { throw unused },
            sessions: { throw unused },
            probeSession: { _ in throw unused },
            openSessionHold: { _ in throw unused },
            scenario: operations,
            waitForInterrupt: {},
            writeStandardOutput: { _ in },
            writeStandardError: { _ in }
        )
    }
}
