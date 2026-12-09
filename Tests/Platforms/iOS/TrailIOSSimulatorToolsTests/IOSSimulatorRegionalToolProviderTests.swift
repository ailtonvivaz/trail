import Foundation
import Synchronization
import Testing
@testable import TrailIOSSimulator
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailIOSSimulatorTools

@Suite("iOS Simulator language, region and time zone")
struct IOSSimulatorRegionalToolProviderTests {
    @Test("Reads languages and region from the global domain and the zone from launchd")
    func readsSettings() async throws {
        try await withRegionalFixture { fixture in
            let guest = RegionalGuest(languages: ["pt-BR", "en-US"], appleLocale: "pt_PT", timeZone: "Asia/Tokyo")
            let toolbox = try fixture.toolbox(guest)
            let result = try await fixture.withAccess { access in
                try await toolbox.regionalSettings(using: access)
            }
            #expect(result.settings.languages == ["pt-BR", "en-US"])
            #expect(result.settings.region == "PT")
            #expect(result.settings.timeZone == .identifier("Asia/Tokyo"))
            #expect(result.settings.effectiveTimeZone == "Asia/Tokyo")
            #expect(result.settings.clock == .automatic)
            #expect(result.settings.capabilities.timeModes == [.automatic, .statusBar])
            #expect(guest.guestCommands.contains(["defaults", "export", "-g", "-"]))
            #expect(guest.guestCommands.contains(["launchctl", "getenv", "TZ"]))
        }
    }

    @Test("The guest tool's answer becomes the lists offered; a missing list stays unknown, garbage is no answer")
    func guestRegionalLists() {
        let full = IOSSimulatorRegionalSupport(
            json: #"{"languages":["en","pt-BR"],"regions":["BR","US"],"timeZones":["America/Sao_Paulo"]}"#
        )
        #expect(
            full == IOSSimulatorRegionalSupport(
                languages: ["en", "pt-BR"], regions: ["BR", "US"], timeZones: ["America/Sao_Paulo"]
            )
        )
        let partial = IOSSimulatorRegionalSupport(json: #"{"languages":null,"regions":["BR"],"timeZones":[]}"#)
        #expect(partial == IOSSimulatorRegionalSupport(languages: nil, regions: ["BR"], timeZones: nil))
        #expect(IOSSimulatorRegionalSupport(json: #"{"languages":null,"regions":null,"timeZones":null}"#) == nil)
        #expect(IOSSimulatorRegionalSupport(json: "dyld: Library not loaded") == nil)
    }

    @Test("No zone set follows the Mac; no languages reads as English")
    func readsDefaults() async throws {
        try await withRegionalFixture { fixture in
            let guest = RegionalGuest(languages: nil, appleLocale: nil, timeZone: nil)
            let toolbox = try fixture.toolbox(guest)
            let result = try await fixture.withAccess { access in
                try await toolbox.regionalSettings(using: access)
            }
            #expect(result.settings.languages == ["en"])
            #expect(result.settings.region == nil)
            #expect(result.settings.timeZone == .automatic)
            #expect(result.settings.effectiveTimeZone == TimeZone.current.identifier)
        }
    }

    @Test("Language and zone are written in the guest, then SpringBoard restarts once")
    func appliesLanguageAndZone() async throws {
        try await withRegionalFixture { fixture in
            let guest = RegionalGuest(languages: ["en-US"], appleLocale: "en_US", timeZone: nil)
            let toolbox = try fixture.toolbox(guest)
            let result = try await fixture.withAccess { access in
                try await toolbox.applyRegionalChanges(
                    RegionalChanges(languages: ["pt-BR", "en-US"], timeZone: .identifier("America/Sao_Paulo")),
                    using: access
                )
            }
            let writes = guest.guestCommands.filter { $0.first == "defaults" && $0.contains("write") }
            #expect(writes == [
                ["defaults", "write", "-g", "AppleLanguages", "-array", "pt-BR", "en-US"],
                ["defaults", "write", "-g", "AppleLocale", "-string", "pt_US"],
            ])
            #expect(guest.guestCommands.contains(["launchctl", "setenv", "TZ", "America/Sao_Paulo"]))
            #expect(guest.guestCommands.filter { $0.contains("kickstart") } == [
                ["launchctl", "kickstart", "-k", "system/com.apple.SpringBoard"],
            ])
            #expect(result.receipt.restartedHomeScreen)
            #expect(result.receipt.relaunchedApplicationID == nil)
            #expect(result.settings.languages == ["pt-BR", "en-US"])
            #expect(result.settings.region == "US")
            #expect(result.settings.timeZone == .identifier("America/Sao_Paulo"))
            let record = try IOSSimulatorTimeZoneFiles(dataDirectory: fixture.dataDirectory).load(fixture.deviceID)
            #expect(record == IOSSimulatorTimeZoneRecord(timeZone: "America/Sao_Paulo", bootIdentity: nil))
        }
    }

    @Test("Region alone rewrites only AppleLocale; automatic zone unsets TZ and forgets it")
    func appliesRegionAndAutomaticZone() async throws {
        try await withRegionalFixture { fixture in
            let files = IOSSimulatorTimeZoneFiles(dataDirectory: fixture.dataDirectory)
            try files.save(.init(timeZone: "Asia/Tokyo", bootIdentity: "boot-1"), for: fixture.deviceID)
            let guest = RegionalGuest(languages: ["pt-BR"], appleLocale: "pt_BR", timeZone: "Asia/Tokyo")
            let toolbox = try fixture.toolbox(guest)
            let result = try await fixture.withAccess { access in
                try await toolbox.applyRegionalChanges(
                    RegionalChanges(region: "PT", timeZone: .automatic),
                    using: access
                )
            }
            let writes = guest.guestCommands.filter { $0.first == "defaults" && $0.contains("write") }
            #expect(writes == [["defaults", "write", "-g", "AppleLocale", "-string", "pt_PT"]])
            #expect(guest.guestCommands.contains(["launchctl", "unsetenv", "TZ"]))
            #expect(result.settings.region == "PT")
            #expect(result.settings.timeZone == .automatic)
            #expect(try files.load(fixture.deviceID) == nil)
        }
    }

    @Test("The in-app time is refused before the device is touched")
    func refusesApplicationClock() async throws {
        try await withRegionalFixture { fixture in
            let guest = RegionalGuest(languages: ["en-US"], appleLocale: "en_US", timeZone: nil)
            let toolbox = try fixture.toolbox(guest)
            await #expect(throws: TrailError.self) {
                try await fixture.withAccess { access in
                    try await toolbox.applyRegionalChanges(
                        RegionalChanges(clock: try RegionalClock(mode: .application, customTime: Date())),
                        using: access
                    )
                }
            }
            #expect(!guest.guestCommands.contains { $0.contains("write") || $0.contains("kickstart") })
            #expect(fixture.statusBar.events.isEmpty)
        }
    }

    // MARK: - Status bar time

    @Test("A status bar time is drawn with no restart and keeps moving")
    func setsStatusBarTime() async throws {
        try await withRegionalFixture { fixture in
            let guest = RegionalGuest(languages: ["en-US"], appleLocale: "en_US", timeZone: "UTC")
            let toolbox = try fixture.toolbox(guest)
            let custom = Date(timeIntervalSince1970: 1_798_148_460) // 2026-12-24 21:41 UTC
            let result = try await fixture.withAccess { access in
                try await toolbox.applyRegionalChanges(
                    RegionalChanges(clock: try RegionalClock(mode: .statusBar, customTime: custom)),
                    using: access
                )
            }
            #expect(fixture.statusBar.events == [.override("2026-12-24T21:41:00.000Z")])
            #expect(!guest.guestCommands.contains { $0.contains("kickstart") })
            #expect(!result.receipt.restartedHomeScreen)
            #expect(result.settings.clock.mode == .statusBar)
            let shown = try #require(result.settings.clock.customTime)
            #expect(abs(shown.timeIntervalSince(custom)) < 60)
            #expect(await fixture.statusBarClock.isTicking(deviceID: fixture.deviceID))
        }
    }

    @Test("Back to the Mac's time clears the bar's time and forgets it")
    func clearsStatusBarTime() async throws {
        try await withRegionalFixture { fixture in
            try await fixture.statusBarClock.set(
                Date(), timeZone: "UTC", deviceID: fixture.deviceID, generation: 0
            )
            let guest = RegionalGuest(languages: ["en-US"], appleLocale: "en_US", timeZone: nil)
            let toolbox = try fixture.toolbox(guest)
            let result = try await fixture.withAccess { access in
                try await toolbox.applyRegionalChanges(RegionalChanges(clock: .automatic), using: access)
            }
            #expect(fixture.statusBar.events.last == .clear)
            #expect(result.settings.clock == .automatic)
            #expect(await fixture.statusBarClock.shownTime(deviceID: fixture.deviceID) == nil)
            #expect(!(await fixture.statusBarClock.isTicking(deviceID: fixture.deviceID)))
        }
    }

    @Test("A zone change draws the status bar time again in the new zone before SpringBoard restarts")
    func reformatsStatusBarTime() async throws {
        try await withRegionalFixture { fixture in
            let custom = Date(timeIntervalSince1970: 1_798_148_460) // 21:41 UTC
            try await fixture.statusBarClock.set(
                custom, timeZone: "UTC", deviceID: fixture.deviceID, generation: 0
            )
            let guest = RegionalGuest(languages: ["en-US"], appleLocale: "en_US", timeZone: "UTC")
            let toolbox = try fixture.toolbox(guest)
            _ = try await fixture.withAccess { access in
                try await toolbox.applyRegionalChanges(RegionalChanges(timeZone: .identifier("Asia/Tokyo")), using: access)
            }
            #expect(guest.guestCommands.contains { $0.contains("kickstart") })
            #expect(fixture.statusBar.events == [.override("2026-12-24T21:41:00.000Z"), .override("2026-12-25T06:41:00.000Z")])
        }
    }

    @Test("A failed write stops before SpringBoard restarts")
    func failedWriteStops() async throws {
        try await withRegionalFixture { fixture in
            let guest = RegionalGuest(languages: ["en-US"], appleLocale: "en_US", timeZone: nil, failWrites: true)
            let toolbox = try fixture.toolbox(guest)
            await #expect(throws: TrailError.self) {
                try await fixture.withAccess { access in
                    try await toolbox.applyRegionalChanges(RegionalChanges(languages: ["fr-FR"]), using: access)
                }
            }
            #expect(!guest.guestCommands.contains { $0.contains("kickstart") })
        }
    }

    // MARK: - Reboot

    @Test("A new boot gets the recorded zone back and SpringBoard restarts")
    func restoresZoneOnNewBoot() async throws {
        let dataDirectory = Self.temporaryDirectory()
        defer { Self.remove(dataDirectory) }
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "IOS-REGIONAL-REBOOT")
        let files = IOSSimulatorTimeZoneFiles(dataDirectory: dataDirectory)
        try files.save(.init(timeZone: "Asia/Tokyo", bootIdentity: nil), for: deviceID)
        let guest = RegionalGuest(languages: ["en-US"], appleLocale: "en_US", timeZone: nil)
        let environment = Self.environment(guest, dataDirectory: dataDirectory)

        await environment.restoreTimeZone(deviceID: deviceID, bootIdentity: "boot-2")

        #expect(guest.guestCommands.contains(["launchctl", "setenv", "TZ", "Asia/Tokyo"]))
        #expect(guest.guestCommands.contains { $0.contains("kickstart") })
        #expect(try files.load(deviceID) == .init(timeZone: "Asia/Tokyo", bootIdentity: "boot-2"))
    }

    @Test("The same boot, or a zone already in place, restarts nothing")
    func restoreIsIdempotent() async throws {
        let dataDirectory = Self.temporaryDirectory()
        defer { Self.remove(dataDirectory) }
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "IOS-REGIONAL-SAME")
        let files = IOSSimulatorTimeZoneFiles(dataDirectory: dataDirectory)

        try files.save(.init(timeZone: "Asia/Tokyo", bootIdentity: "boot-1"), for: deviceID)
        let untouched = RegionalGuest(languages: ["en-US"], appleLocale: "en_US", timeZone: nil)
        await Self.environment(untouched, dataDirectory: dataDirectory)
            .restoreTimeZone(deviceID: deviceID, bootIdentity: "boot-1")
        #expect(untouched.guestCommands.isEmpty)

        try files.save(.init(timeZone: "Asia/Tokyo", bootIdentity: nil), for: deviceID)
        let inPlace = RegionalGuest(languages: ["en-US"], appleLocale: "en_US", timeZone: "Asia/Tokyo")
        await Self.environment(inPlace, dataDirectory: dataDirectory)
            .restoreTimeZone(deviceID: deviceID, bootIdentity: "boot-1")
        #expect(inPlace.guestCommands == [["launchctl", "getenv", "TZ"]])
        #expect(try files.load(deviceID) == .init(timeZone: "Asia/Tokyo", bootIdentity: "boot-1"))
    }

    @Test("A silent nonzero getenv reads as unset; one with output is an error")
    func getenvExitCodeIsNotAContract() async throws {
        let dataDirectory = Self.temporaryDirectory()
        defer { Self.remove(dataDirectory) }
        let silent = RegionalGuest(languages: nil, appleLocale: nil, timeZone: nil, unsetGetenv: (1, ""))
        #expect(try await Self.environment(silent, dataDirectory: dataDirectory).timeZone(udid: "U") == nil)
        let noisy = RegionalGuest(languages: nil, appleLocale: nil, timeZone: nil, unsetGetenv: (1, "device not booted"))
        await #expect(throws: TrailError.self) {
            _ = try await Self.environment(noisy, dataDirectory: dataDirectory).timeZone(udid: "U")
        }
    }

    @Test("No record touches nothing")
    func noRecordNoCommands() async throws {
        let dataDirectory = Self.temporaryDirectory()
        defer { Self.remove(dataDirectory) }
        let guest = RegionalGuest(languages: ["en-US"], appleLocale: "en_US", timeZone: nil)
        await Self.environment(guest, dataDirectory: dataDirectory).restoreTimeZone(
            deviceID: try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "IOS-REGIONAL-NONE"),
            bootIdentity: "boot-1"
        )
        #expect(guest.guestCommands.isEmpty)
    }

    // MARK: - Parsing

    @Test("launchctl print gives the pid only while the job runs")
    func parsesSpringBoardPrint() {
        #expect(IOSSimulatorRegionalEnvironment.runningProcessID(fromPrint: """
        system/com.apple.SpringBoard = {
        \tstate = running
        \tpid = 4242
        }
        """) == 4242)
        #expect(IOSSimulatorRegionalEnvironment.runningProcessID(fromPrint: """
        system/com.apple.SpringBoard = {
        \tstate = spawn scheduled
        \tpid = 4242
        }
        """) == nil)
    }

    @Test("Unknown device languages are skipped and duplicates folded")
    func normalizesDeviceLanguages() {
        let (languages, region) = IOSSimulatorToolsProvider.languagesAndRegion(from: [
            "AppleLanguages": ["pt-BR", "pt_BR", "x-klingon", "en"],
        ])
        #expect(languages == ["pt-BR", "en"])
        #expect(region == "BR")
    }

    private static func environment(_ guest: RegionalGuest, dataDirectory: URL) -> IOSSimulatorRegionalEnvironment {
        IOSSimulatorRegionalEnvironment(
            configuration: IOSSimulatorConfiguration(
                dataDirectory: dataDirectory,
                xcrunPath: "/usr/bin/xcrun-regional-test"
            ),
            commandExecutor: guest,
            pollInterval: .milliseconds(1)
        )
    }

    static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-regional-\(UUID().uuidString)", isDirectory: true)
    }

    static func remove(_ directory: URL) {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            Issue.record("Could not remove \(directory.path): \(error)")
        }
    }
}

// MARK: - Fixture

private func withRegionalFixture<Result: Sendable>(
    _ operation: (RegionalRuntimeFixture) async throws -> Result
) async throws -> Result {
    let fixture = try RegionalRuntimeFixture()
    defer { IOSSimulatorRegionalToolProviderTests.remove(fixture.dataDirectory) }
    do {
        let result = try await operation(fixture)
        _ = await fixture.runtime.shutdown()
        return result
    } catch {
        _ = await fixture.runtime.shutdown()
        throw error
    }
}

private struct RegionalRuntimeFixture: Sendable {
    let deviceID: DeviceID
    let statusBar = RecordingStatusBar()
    let statusBarClock: IOSSimulatorStatusBarClock
    let runtime: RuntimeCoordinator
    let owner: SessionOwnerRequest
    let dataDirectory: URL

    init() throws {
        deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "IOS-REGIONAL-TEST")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Regional Simulator",
            runtime: "iOS test",
            observedState: .started,
            bootIdentity: "boot-regional",
            observedMonotonicNanoseconds: 1
        )
        runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-regional",
            adapters: [FakeSessionAdapter(namespace: .iOSSimulator, devices: [device])],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "regional-tests",
            operation: "regional",
            correlationID: "regional-tests"
        )
        dataDirectory = IOSSimulatorRegionalToolProviderTests.temporaryDirectory()
        statusBarClock = IOSSimulatorStatusBarClock(dataDirectory: dataDirectory, overriding: statusBar, hostTimeZone: .gmt)
    }

    func toolbox(_ guest: RegionalGuest) throws -> TrailToolbox {
        try TrailToolbox(providers: [IOSSimulatorToolsProvider(
            configuration: IOSSimulatorConfiguration(
                dataDirectory: dataDirectory,
                xcrunPath: "/usr/bin/xcrun-regional-test"
            ),
            commandExecutor: guest,
            statusBarClock: statusBarClock
        )])
    }

    func withAccess<Result: Sendable>(
        _ operation: @Sendable (DeviceSessionAccess) async throws -> Result
    ) async throws -> Result {
        try await runtime.withSession(deviceID: deviceID, owner: owner, operation: operation)
    }
}

/// A Simulator guest in memory: its global preferences, `launchd_sim`'s `TZ`, and SpringBoard,
/// whose pid changes on each kickstart. Records every `simctl spawn` without its udid.
private final class RegionalGuest: SimulatorCommandExecuting, Sendable {
    private struct State: Sendable {
        var languages: [String]?
        var appleLocale: String?
        var timeZone: String?
        var springBoardPID: Int32 = 100
        var failWrites: Bool
        /// What `launchctl getenv TZ` does when TZ is unset: exit code and stderr.
        var unsetGetenv: (code: Int32, error: String) = (0, "")
        var guestCommands: [[String]] = []
    }

    private let state: Mutex<State>

    init(
        languages: [String]?,
        appleLocale: String?,
        timeZone: String?,
        failWrites: Bool = false,
        unsetGetenv: (code: Int32, error: String) = (0, "")
    ) {
        var initial = State(languages: languages, appleLocale: appleLocale, timeZone: timeZone, failWrites: failWrites)
        initial.unsetGetenv = unsetGetenv
        state = Mutex(initial)
    }

    var guestCommands: [[String]] { state.withLock { $0.guestCommands } }

    func run(_ command: SimulatorCommand, timeoutNanoseconds _: UInt64) async throws -> SimulatorCommandResult {
        let arguments = command.arguments
        guard arguments.starts(with: ["simctl", "spawn"]), arguments.count > 3 else { return Self.ok() }
        let guest = Array(arguments.dropFirst(3))
        return try state.withLock { state in
            state.guestCommands.append(guest)
            switch guest {
            case ["defaults", "export", "-g", "-"]:
                var domain: [String: Any] = [:]
                if let languages = state.languages { domain["AppleLanguages"] = languages }
                if let locale = state.appleLocale { domain["AppleLocale"] = locale }
                let data = try PropertyListSerialization.data(fromPropertyList: domain, format: .xml, options: 0)
                return Self.ok(String(decoding: data, as: UTF8.self))
            case let write where write.starts(with: ["defaults", "write", "-g"]):
                if state.failWrites {
                    return SimulatorCommandResult(termination: .exited(1), standardOutput: "", standardError: "denied")
                }
                if write[3] == "AppleLanguages" { state.languages = Array(write.dropFirst(5)) }
                if write[3] == "AppleLocale" { state.appleLocale = write[5] }
                return Self.ok()
            case ["launchctl", "getenv", "TZ"]:
                if let zone = state.timeZone { return Self.ok("\(zone)\n") }
                if state.unsetGetenv.code == 0 { return Self.ok() }
                return SimulatorCommandResult(
                    termination: .exited(state.unsetGetenv.code), standardOutput: "", standardError: state.unsetGetenv.error
                )
            case let set where set.starts(with: ["launchctl", "setenv", "TZ"]):
                state.timeZone = set[3]
                return Self.ok()
            case ["launchctl", "unsetenv", "TZ"]:
                state.timeZone = nil
                return Self.ok()
            case ["launchctl", "kickstart", "-k", "system/com.apple.SpringBoard"]:
                state.springBoardPID += 1
                return Self.ok()
            case ["launchctl", "print", "system/com.apple.SpringBoard"]:
                return Self.ok("system/com.apple.SpringBoard = {\n\tstate = running\n\tpid = \(state.springBoardPID)\n}\n")
            default:
                return SimulatorCommandResult(termination: .exited(64), standardOutput: "", standardError: "unexpected")
            }
        }
    }

    func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        CompletedRegionalCommand()
    }

    static func ok(_ output: String = "") -> SimulatorCommandResult {
        SimulatorCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
    }
}

private struct CompletedRegionalCommand: SimulatorRunningCommand {
    func wait() async throws -> SimulatorCommandResult { RegionalGuest.ok() }
    func terminate() async -> SimulatorCommandResult? { RegionalGuest.ok() }
}

/// The status bar in memory: every override and clear, in order.
final class RecordingStatusBar: IOSSimulatorStatusBarOverriding {
    enum Event: Equatable, Sendable {
        case override(String)
        case clear
    }

    private let recorded = Mutex<[Event]>([])
    private let failing = Mutex(false)

    var events: [Event] { recorded.withLock { $0 } }


    func fail(_ value: Bool) { failing.withLock { $0 = value } }

    func overrideTime(_ text: String, udid _: String) async throws {
        if failing.withLock({ $0 }) { throw TrailError(code: .deviceNotReady, message: "not booted") }
        recorded.withLock { $0.append(.override(text)) }
    }

    func clearTime(udid _: String) async throws {
        recorded.withLock { $0.append(.clear) }
    }
}
