import Foundation
import Synchronization
import Testing
import TrailRuntime

@testable import TrailAndroidDevice

/// Fake clock: every sleep returns after a short real yield, so the feeder loop turns fast.
private struct TickClock: RuntimeClock {
    func now() -> UInt64 { 0 }
    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        try await Task.sleep(nanoseconds: 1_000_000)
    }
}

private struct ShellFailure: Error {}

@Suite("AndroidMockLocation")
struct AndroidMockLocationTests {
    @Test func parsesAllowFromAppOps() {
        #expect(AndroidMockLocation.parseAppOpMode("MOCK_LOCATION: allow; time=+1m2s ago") == "allow")
    }

    @Test func parsesDefaultWhenNoOperations() {
        #expect(AndroidMockLocation.parseAppOpMode("No operations.") == "default")
    }

    @Test func parsesUnknownAsNil() {
        #expect(AndroidMockLocation.parseAppOpMode("Error: nothing useful") == nil)
    }

    @Test func enableScriptSetsAppOpBeforeProviders() throws {
        let script = AndroidMockLocation.enableScript(latitude: -23.5505, longitude: -46.6333)
        let appOp = try #require(script.range(of: "appops set com.android.shell android:mock_location allow"))
        let add = try #require(script.range(of: "add-test-provider"))
        #expect(appOp.lowerBound < add.lowerBound)
    }

    @Test func coordinatesUseDotDecimal() {
        #expect(AndroidMockLocation.coordinate(-23.5505) == "-23.5505000")
        let script = AndroidMockLocation.feedScript(latitude: -23.5505, longitude: -46.6333)
        #expect(script.contains("-23.5505000,-46.6333000"))
    }

    @Test func parseEnableReadsMarkers() {
        let output = """
            @@trail-rc-add-gps=0
            @@trail-rc-set-gps=0
            @@trail-rc-add-network=0
            @@trail-rc-set-network=0
            @@trail-rc-add-fused=1
            @@trail-rc-set-fused=1
            @@trail-appop
            MOCK_LOCATION: allow; time=+3s ago
            """
        let result = AndroidMockLocation.parseEnable(output)
        #expect(result.addedProviders == ["gps", "network"])
        #expect(result.fedProviders == ["gps", "network"])
        #expect(result.appOpMode == "allow")
    }

    @Test func restoreScriptRemovesProvidersAndSetsMode() {
        let restore = AndroidMockLocationRestore(appOpMode: "default", providers: ["gps", "fused"])
        let script = AndroidMockLocation.restoreScript(restore)
        #expect(script.contains("remove-test-provider gps"))
        #expect(script.contains("remove-test-provider fused"))
        #expect(!script.contains("remove-test-provider network"))
        #expect(script.contains("appops set com.android.shell android:mock_location default"))
    }

    @Test func restoreRoundTripsThroughJSON() throws {
        let restore = AndroidMockLocationRestore(appOpMode: "ignore", providers: ["gps", "network"])
        let data = try JSONEncoder().encode(restore)
        #expect(try JSONDecoder().decode(AndroidMockLocationRestore.self, from: data) == restore)
    }

    @Test func feederRefeedsUntilStopped() async throws {
        let calls = Mutex(0)
        let feeder = AndroidMockLocationFeeder(
            shell: { _ in calls.withLock { $0 += 1 }; return "@@trail-rc-set-gps=0" },
            intervalNanoseconds: 1,
            clock: TickClock()
        )
        await feeder.start(latitude: 1, longitude: 2)
        try await waitUntil { calls.withLock { $0 } >= 2 }
        await feeder.stop()
        let atStop = calls.withLock { $0 }
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(calls.withLock { $0 } == atStop)
    }

    @Test func feederUsesLatestCoordinates() async throws {
        let scripts = Mutex<[String]>([])
        let feeder = AndroidMockLocationFeeder(
            shell: { script in scripts.withLock { $0.append(script) }; return "@@trail-rc-set-gps=0" },
            intervalNanoseconds: 1,
            clock: TickClock()
        )
        await feeder.start(latitude: 1, longitude: 2)
        await feeder.update(latitude: 10, longitude: 20)
        try await waitUntil { scripts.withLock { $0.last?.contains("10.0000000,20.0000000") == true } }
        await feeder.stop()
    }

    @Test(arguments: [false, true])
    func feederStopsAfterThreeFailures(shellThrows: Bool) async throws {
        let calls = Mutex(0)
        let feeder = AndroidMockLocationFeeder(
            shell: { _ in
                calls.withLock { $0 += 1 }
                if shellThrows { throw ShellFailure() }
                return "@@trail-rc-set-gps=1\n@@trail-rc-set-network=0"
            },
            intervalNanoseconds: 1,
            clock: TickClock()
        )
        await feeder.start(latitude: 1, longitude: 2)
        try await waitUntil { await !feeder.isRunning }
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(calls.withLock { $0 } == 3)
        await feeder.stop()
    }

    private func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        Issue.record("condition not reached")
    }
}
