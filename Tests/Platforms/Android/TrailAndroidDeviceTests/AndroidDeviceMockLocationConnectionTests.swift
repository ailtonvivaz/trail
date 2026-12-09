import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidDevice

/// An adb shell that answers the mock location scripts the way the moto g54 did (S-A2b): the app
/// op mode is state, `add-test-provider` can be refused, and the restore script puts the mode back.
private actor FakeMockLocationShell: AndroidDeviceShellRunning {
    var appOp: String
    var refuseGps = false
    /// The enable script succeeds on every provider but the app op stays as it was (silent OEM refusal).
    var ignoresAppOpSet = false
    private(set) var scripts: [String] = []

    init(appOp: String = "default") { self.appOp = appOp }

    func setRefuseGps(_ value: Bool) { refuseGps = value }
    func setIgnoresAppOpSet(_ value: Bool) { ignoresAppOpSet = value }

    func run(adbSerial _: String, command: String, timeoutNanoseconds _: UInt64) async throws -> String {
        scripts.append(command)
        var lines: [String] = []
        for line in command.split(separator: "\n") {
            if line.hasPrefix("appops set com.android.shell android:mock_location ") {
                let mode = line.split(separator: " ").last.map(String.init) ?? appOp
                if !ignoresAppOpSet || mode == "default" { appOp = mode }
            } else if line.hasPrefix("cmd location providers add-test-provider gps"), refuseGps {
                lines.append("@@trail-rc-add-gps=1")
            } else if line.contains("@@trail-rc-") {
                // `…; echo @@trail-rc-add-gps=$?` or `…set-gps=$?`: the command succeeded.
                if let range = line.range(of: "@@trail-rc-") {
                    let marker = line[range.lowerBound...].replacingOccurrences(of: "$?", with: "0")
                    if !(refuseGps && marker.hasSuffix("-gps=0")) { lines.append(marker) }
                }
            } else if line == "echo @@trail-appop" {
                lines.append("@@trail-appop")
            } else if line == AndroidMockLocation.readAppOpScript {
                lines.append(appOp == "default" ? "No operations." : "MOCK_LOCATION: \(appOp); time=+1s ago")
            }
        }
        return lines.joined(separator: "\n")
    }
}

@Suite("AndroidDeviceSessionConnection mock location")
struct AndroidDeviceMockLocationConnectionTests {
    private func connection(
        _ shell: FakeMockLocationShell,
        runner: FakeRunner = FakeRunner()
    ) throws -> AndroidDeviceSessionConnection {
        try makeConnection(shell: DeviceShell(), runner: runner, shellRunner: shell)
    }

    @Test("set and move put the Play Services fused provider on the same place through the Runner")
    func simulateDrivesTheFusedMock() async throws {
        let runner = FakeRunner()
        let connection = try connection(FakeMockLocationShell(), runner: runner)
        _ = try await connection.mockLocationOriginal()
        try await connection.simulateLocation(latitude: -23.5, longitude: -46.6)
        try await connection.simulateLocation(latitude: -22.9, longitude: -43.2)
        #expect(await runner.fusedMockCalls == ["set -23.5,-46.6", "set -22.9,-43.2"])
    }

    @Test("clear takes the fused provider out of mock mode as well as the test providers")
    func clearEndsTheFusedMock() async throws {
        let runner = FakeRunner()
        let shell = FakeMockLocationShell()
        let connection = try connection(shell, runner: runner)
        _ = try await connection.mockLocationOriginal()
        try await connection.simulateLocation(latitude: -23.5, longitude: -46.6)
        try await connection.clearSimulatedLocation()
        #expect(await runner.fusedMockCalls.last == "clear")
        #expect(await shell.appOp == "default")
    }

    @Test("the end-of-Session restore takes the fused provider out of mock mode")
    func restoreEndsTheFusedMock() async throws {
        let runner = FakeRunner()
        let connection = try connection(FakeMockLocationShell(), runner: runner)
        let original = try await connection.mockLocationOriginal()
        try await connection.simulateLocation(latitude: -23.5, longitude: -46.6)
        try await connection.restore(DeviceRestoreEntry(
            key: .locationSimulation,
            original: try JSONEncoder().encode(original),
            lifetime: .session,
            owner: DeviceRestoreProcess.owner,
            sessionID: "s",
            recordedAt: Date()
        ))
        #expect(await runner.fusedMockCalls.last == "clear")
    }

    @Test("a Runner that cannot mock the fused provider leaves the test providers simulating")
    func fusedMockFailureKeepsTheTestProviders() async throws {
        let runner = FakeRunner()
        await runner.failFusedMock(with: TrailError(code: .runnerUnavailable, message: "gone"))
        let shell = FakeMockLocationShell()
        let connection = try connection(shell, runner: runner)
        _ = try await connection.mockLocationOriginal()
        try await connection.simulateLocation(latitude: -23.5, longitude: -46.6)
        #expect(await connection.mockLocation?.feeder.isRunning == true)
        #expect(await shell.appOp == "allow")
        try await connection.clearSimulatedLocation()
        #expect(await shell.appOp == "default")
    }

    @Test("an app op that stays off after the enable script is refused as mock_location_appop")
    func enableRefusedWhenAppOpNotAllow() async throws {
        let shell = FakeMockLocationShell()
        await shell.setIgnoresAppOpSet(true)
        let connection = try connection(shell)
        _ = try await connection.mockLocationOriginal()
        do {
            try await connection.simulateLocation(latitude: -23.5, longitude: -46.6)
            Issue.record("expected a refusal")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details.contains { $0.key == "gate" && $0.value == "mock_location_appop" })
            #expect(error.details.contains { $0.key == "reason" && $0.value == "blocked_by_oem" })
        }
        #expect(await connection.mockLocation == nil)
    }

    @Test("a gps provider that Android refuses is mock_location_provider")
    func enableRefusedWhenGpsFails() async throws {
        let shell = FakeMockLocationShell()
        await shell.setRefuseGps(true)
        let connection = try connection(shell)
        _ = try await connection.mockLocationOriginal()
        do {
            try await connection.simulateLocation(latitude: -23.5, longitude: -46.6)
            Issue.record("expected a refusal")
        } catch let error as TrailError {
            #expect(error.details.contains { $0.key == "gate" && $0.value == "mock_location_provider" })
        }
        #expect(await connection.mockLocation == nil)
    }

    @Test("clear stops the feeder and puts the original app op mode back")
    func clearRestoresOriginalMode() async throws {
        let shell = FakeMockLocationShell(appOp: "ignore")
        let connection = try connection(shell)
        let original = try await connection.mockLocationOriginal()
        #expect(original.appOpMode == "ignore")
        try await connection.simulateLocation(latitude: -23.5, longitude: -46.6)
        #expect(await shell.appOp == "allow")
        #expect(await connection.mockLocation?.feeder.isRunning == true)
        // A second call only moves the feeder: the original stays the first one.
        try await connection.simulateLocation(latitude: -22.9, longitude: -43.2)
        #expect(try await connection.mockLocationOriginal().appOpMode == "ignore")
        try await connection.clearSimulatedLocation()
        #expect(await shell.appOp == "ignore")
        #expect(await connection.mockLocation == nil)
    }

    @Test("a new place feeds again after the feeder gave up: the second call restarts a stopped loop")
    func simulateRestartsAFeederThatGaveUp() async throws {
        let connection = try connection(FakeMockLocationShell(appOp: "ignore"))
        try await connection.simulateLocation(latitude: -23.5, longitude: -46.6)
        let feeder = try #require(await connection.mockLocation?.feeder)
        // The state after three failed feeds: the loop ended, the simulation is still recorded.
        await feeder.stop()
        #expect(await feeder.isRunning == false)
        try await connection.simulateLocation(latitude: -22.9, longitude: -43.2)
        #expect(await feeder.isRunning == true)
    }

    @Test("a ledger entry stops the feeder and restores, whatever Session wrote it")
    func restoreEntryStopsFeederAndRestores() async throws {
        let shell = FakeMockLocationShell(appOp: "default")
        let connection = try connection(shell)
        let original = try await connection.mockLocationOriginal()
        try await connection.simulateLocation(latitude: -23.5, longitude: -46.6)
        let feeder = try #require(await connection.mockLocation?.feeder)
        let entry = DeviceRestoreEntry(
            key: .locationSimulation,
            original: try JSONEncoder().encode(original),
            lifetime: .session,
            owner: DeviceRestoreProcess.owner,
            sessionID: "s",
            recordedAt: Date()
        )
        try await connection.restore(entry)
        #expect(await feeder.isRunning == false)
        #expect(await shell.appOp == "default")
        #expect(await connection.mockLocation == nil)

        let other = DeviceRestoreEntry(
            key: DeviceRestoreKey(rawValue: "ios.unknown"),
            original: Data(),
            lifetime: .session,
            owner: DeviceRestoreProcess.owner,
            sessionID: "s",
            recordedAt: Date()
        )
        await #expect(throws: TrailError.self) { try await connection.restore(other) }
    }

    @Test("a restore that leaves another mode is an error, so the entry stays")
    func restoreThatDoesNotStickFails() async throws {
        let shell = FakeMockLocationShell(appOp: "default")
        await shell.setIgnoresAppOpSet(true)
        let connection = try connection(shell)
        let restore = AndroidMockLocationRestore(appOpMode: "ignore", providers: ["gps"])
        let entry = DeviceRestoreEntry(
            key: .locationSimulation,
            original: try JSONEncoder().encode(restore),
            lifetime: .session,
            owner: DeviceRestoreProcess.owner,
            sessionID: "s",
            recordedAt: Date()
        )
        await #expect(throws: TrailError.self) { try await connection.restore(entry) }
    }

    @Test("shutdown ends the feeder")
    func shutdownStopsFeeder() async throws {
        let shell = FakeMockLocationShell()
        let connection = try connection(shell)
        _ = try await connection.mockLocationOriginal()
        try await connection.simulateLocation(latitude: -23.5, longitude: -46.6)
        let feeder = try #require(await connection.mockLocation?.feeder)
        #expect(await feeder.isRunning)
        _ = await connection.shutdown()
        #expect(await feeder.isRunning == false)
    }
}
