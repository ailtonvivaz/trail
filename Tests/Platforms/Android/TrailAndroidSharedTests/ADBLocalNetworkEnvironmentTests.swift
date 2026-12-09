import Testing
import TrailRuntime
@testable import TrailAndroidShared

/// Binds a process-wide value: one suite, serialized, and it leaves the gate open like a test process expects.
@Suite("adb's mDNS follows the user's Wi-Fi gesture", .serialized, .timeLimit(.minutes(1)))
struct ADBLocalNetworkEnvironmentTests {
    private func environment(of executor: AndroidSubprocessCommandExecutor, extra: [String: String] = [:]) async throws -> String {
        try await executor.run(
            AndroidCommand(executable: "/usr/bin/env", arguments: [], environment: extra),
            timeoutNanoseconds: 10_000_000_000
        ).standardOutput
    }

    @Test("Before the gesture every child gets ADB_MDNS=0; after it the environment is left alone")
    func childrenFollowTheIntent() async throws {
        let intent = LocalNetworkIntent()
        ADBLocalNetworkEnvironment.bind(intent)
        defer { ADBLocalNetworkEnvironment.bind(LocalNetworkIntent(isGranted: true)) }
        let executor = AndroidSubprocessCommandExecutor()

        #expect(ADBLocalNetworkEnvironment.overrides == ["ADB_MDNS": "0", "ADB_MDNS_OPENSCREEN": "0"])
        let before = try await environment(of: executor)
        #expect(before.contains("ADB_MDNS=0"))
        #expect(before.contains("ADB_MDNS_OPENSCREEN=0"))

        intent.grant()
        #expect(ADBLocalNetworkEnvironment.overrides.isEmpty)
        #expect(try await environment(of: executor).contains("ADB_MDNS=0") == false)
    }

    @Test("Nothing bound means off, and a command's own environment wins")
    func unboundIsSafeAndCommandWins() async throws {
        ADBLocalNetworkEnvironment.bind(LocalNetworkIntent())
        defer { ADBLocalNetworkEnvironment.bind(LocalNetworkIntent(isGranted: true)) }
        let output = try await environment(of: AndroidSubprocessCommandExecutor(), extra: ["ADB_MDNS": "1"])
        #expect(output.contains("ADB_MDNS=1"))
        #expect(output.contains("ADB_MDNS=0") == false)
    }
}
