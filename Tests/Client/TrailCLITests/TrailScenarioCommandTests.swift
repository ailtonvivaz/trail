import ArgumentParser
import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

struct TrailScenarioCommandTests {
    @Test("scenario run --confirm reaches the start as this call's confirmation", arguments: [false, true])
    func confirmation(confirmed: Bool) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".trail")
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
            throw TrailClientError(code: .claimConflict, message: "A Scenario Run is already running on this device.")
        }
        let arguments = ["scenario", "run", file.path, "--device", "ios:one"] + (confirmed ? ["--confirm"] : [])
        let environment = Self.environment(operations)
        await #expect(throws: ExitCode.failure) {
            try await TrailCommand.execute(arguments: arguments, environment: environment)
        }
        #expect(calls.withLock { $0 } == [confirmed])
    }

    @Test("scenario validate says which applications the Scenario erases")
    func validationNamesErasedApps() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".trail")
        try "name: Example\napp: com.example.app\nsteps:\n  - clearData".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        var operations = TrailCLIScenarioOperations.unconfigured
        operations.validate = { _, _ in
            try JSONDecoder().decode(TrailScenarioValidation.self, from: Data(#"""
            {"valid":true,"diagnostics":[],"summary":{"name":"Example","app":"com.example.app","steps":1,"erasesDataFor":["com.example.app"],"variables":[]}}
            """#.utf8))
        }
        let validation = try await operations.validate("", file.path)
        #expect(validation.erasureWarning == " This Scenario erases app data for com.example.app.")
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
