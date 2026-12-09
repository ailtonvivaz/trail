import Foundation
import Testing
import TrailAndroidEmulator
import TrailAndroidShared
@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

@Suite("Android Emulator Regional Tools")
struct AndroidEmulatorRegionalToolProviderTests {
    private static let separator = AndroidEmulatorToolsProvider.regionalReadSeparator

    private static func readOutput(autoZone: String, autoTime: String, zone: String, epoch: Int) -> String {
        [autoZone, autoTime, zone, String(epoch)].joined(separator: "\n\(separator)\n") + "\n"
    }

    private static func provider(
        executor: AndroidEnvironmentCommandExecutor
    ) -> AndroidEmulatorToolsProvider {
        AndroidEmulatorToolsProvider(tools: androidEnvironmentHostTools(), commandExecutor: executor)
    }

    // MARK: - Pure parts

    @Test("Automatic zone and clock read as automatic, with the zone property as effective zone")
    func parsesAutomatic() throws {
        let parsed = try AndroidEmulatorToolsProvider.parseRegionalEnvironment(
            Self.readOutput(autoZone: "1", autoTime: "1", zone: "America/Sao_Paulo", epoch: 1_700_000_000)
        )
        #expect(parsed.autoTimeZone)
        #expect(parsed.autoTime)
        #expect(parsed.timeZone == "America/Sao_Paulo")
        #expect(parsed.deviceTime == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test("Manual zone and clock read as manual")
    func parsesManual() throws {
        let parsed = try AndroidEmulatorToolsProvider.parseRegionalEnvironment(
            Self.readOutput(autoZone: "0", autoTime: "0", zone: "Asia/Tokyo", epoch: 5)
        )
        #expect(!parsed.autoTimeZone)
        #expect(!parsed.autoTime)
        #expect(parsed.timeZone == "Asia/Tokyo")
    }

    @Test("A setting never written (null or empty) reads as automatic, Android's default")
    func parsesUnsetAsAutomatic() throws {
        let parsed = try AndroidEmulatorToolsProvider.parseRegionalEnvironment(
            Self.readOutput(autoZone: "null", autoTime: "", zone: "UTC", epoch: 5)
        )
        #expect(parsed.autoTimeZone)
        #expect(parsed.autoTime)
    }

    @Test("An unreadable shell answer is a protocol mismatch")
    func rejectsGarbage() {
        #expect(throws: TrailError.self) {
            try AndroidEmulatorToolsProvider.parseRegionalEnvironment("nonsense")
        }
    }

    @Test("Locales are normalized, invalid ones skipped, region comes from the first")
    func languagesAndRegion() {
        let (languages, region) = AndroidEmulatorToolsProvider.languagesAndRegion(
            from: ["pt_BR", "zz-ZZ-bogus", "en-US", "pt-BR"]
        )
        #expect(languages == ["pt-BR", "en-US"])
        #expect(region == "BR")
        #expect(AndroidEmulatorToolsProvider.languagesAndRegion(from: []).0 == ["en"])
    }

    @Test("BCP 47 extension and private-use subtags are dropped before validation")
    func stripsLocaleExtensions() {
        let (languages, region) = AndroidEmulatorToolsProvider.languagesAndRegion(
            from: ["pt-BR-u-mu-celsius", "en-US-x-lvariant-POSIX", "de-DE-t-en"]
        )
        #expect(languages == ["pt-BR", "en-US", "de-DE"])
        #expect(region == "BR")
    }

    @Test("Zone and clock changes become the exact shell commands")
    func writeScripts() throws {
        let zone = try AndroidEmulatorToolsProvider.regionalWriteScript(
            RegionalChanges(timeZone: .identifier("America/Sao_Paulo"))
        )
        #expect(zone == "settings put global auto_time_zone 0 && cmd alarm set-timezone 'America/Sao_Paulo'")
        #expect(
            try AndroidEmulatorToolsProvider.regionalWriteScript(RegionalChanges(timeZone: .automatic))
                == "settings put global auto_time_zone 1"
        )
        #expect(
            try AndroidEmulatorToolsProvider.regionalWriteScript(RegionalChanges(clock: .automatic))
                == "settings put global auto_time 1"
        )
        let manual = try RegionalClock(mode: .manual, customTime: Date(timeIntervalSince1970: 1_700_000_000.5))
        #expect(
            try AndroidEmulatorToolsProvider.regionalWriteScript(RegionalChanges(clock: manual))
                == "settings put global auto_time 0 && { cmd alarm set-time 1700000000500 || { settings put global auto_time 1; false; }; }"
        )
        #expect(try AndroidEmulatorToolsProvider.regionalWriteScript(RegionalChanges(languages: ["en"])) == nil)
    }

    @Test("An unknown or shell-unsafe zone is refused before any shell string exists")
    func refusesBadZone() {
        for bad in ["Mars/Base", "UTC'; reboot; '", ""] {
            #expect(throws: TrailError.self) {
                try AndroidEmulatorToolsProvider.regionalWriteScript(
                    RegionalChanges(timeZone: .identifier(bad))
                )
            }
        }
    }

    @Test("What the apply refuses (a region, a bad zone) the preview's validation refuses too")
    func previewValidationRefusesLikeApply() {
        #expect(throws: TrailError.self) {
            try AndroidEmulatorToolsProvider.validatedRegionalScript(RegionalChanges(region: "PT"))
        }
        #expect(throws: TrailError.self) {
            try AndroidEmulatorToolsProvider.validatedRegionalScript(RegionalChanges(timeZone: .identifier("Mars/Base")))
        }
        #expect(throws: Never.self) {
            _ = try AndroidEmulatorToolsProvider.validatedRegionalScript(RegionalChanges(languages: ["en"]))
        }
    }

    @Test("Discovery is ready only with the Runner connection and adb")
    func capability() throws {
        let provider = Self.provider(executor: AndroidEnvironmentCommandExecutor())
        let ready = provider.regionalCapability(runnerReady: true)
        #expect(ready.status == .ready)
        #expect(ready.operations.map(\.id) == ["get", "set"])
        let missing = provider.regionalCapability(runnerReady: false)
        #expect(missing.status == .unavailable)
        #expect(missing.diagnostic?.code == "android_regional_runner_unavailable")
    }

    @Test("Discovery marks regional ready only when the Runner answers the regional probe")
    func discoveryProbesRunnerRegionalBridge() async throws {
        let executor = AndroidEnvironmentCommandExecutor()
        for supported in [true, false] {
            try await withRegionalFixture(locales: ["en-US"], regionalSupported: supported) { fixture in
                let toolbox = try TrailToolbox(providers: [Self.provider(executor: executor)])
                let report = try await toolbox.capabilities(using: fixture.handle.access)
                let regional = try #require(report.capabilities.first(where: { $0.id == .regional }))
                #expect(regional.status == (supported ? .ready : .unavailable))
            }
        }
    }

    // MARK: - Through the toolbox

    @Test("Read reports languages, region, zone and clock from the Runner and the shell")
    func readsSettings() async throws {
        let executor = AndroidEnvironmentCommandExecutor(shellOutputs: [
            AndroidEmulatorToolsProvider.regionalReadScript:
                Self.readOutput(autoZone: "0", autoTime: "1", zone: "Asia/Tokyo", epoch: 1_700_000_000),
        ])
        try await withRegionalFixture(locales: ["en-GB", "pt-BR"]) { fixture in
            let toolbox = try TrailToolbox(providers: [Self.provider(executor: executor)])
            let result = try await toolbox.regionalSettings(using: fixture.handle.access)
            let settings = result.settings
            #expect(settings.languages == ["en-GB", "pt-BR"])
            #expect(settings.region == "GB")
            #expect(settings.timeZone == .identifier("Asia/Tokyo"))
            #expect(settings.effectiveTimeZone == "Asia/Tokyo")
            #expect(settings.clock == .automatic)
            #expect(settings.deviceTime == Date(timeIntervalSince1970: 1_700_000_000))
            // The probe has no lists to give: the read still succeeds, without `supported`.
            #expect(settings.capabilities == .androidEmulator)
        }
    }

    @Test("The device's own languages and time zones land in capabilities.supported")
    func readsSupportedLists() async throws {
        let executor = AndroidEnvironmentCommandExecutor(shellOutputs: [
            AndroidEmulatorToolsProvider.regionalReadScript:
                Self.readOutput(autoZone: "1", autoTime: "1", zone: "UTC", epoch: 1_700_000_000),
        ])
        let lists = AndroidRunnerRegionalSupported(
            languages: ["en-US", "pt-BR"],
            timeZones: ["America/Sao_Paulo", "Asia/Tokyo"]
        )
        try await withRegionalFixture(locales: ["en-US"], supportedLists: lists) { fixture in
            let toolbox = try TrailToolbox(providers: [Self.provider(executor: executor)])
            let settings = try await toolbox.regionalSettings(using: fixture.handle.access).settings
            #expect(
                settings.capabilities
                    == RegionalCapabilities.androidEmulator.with(
                        supported: RegionalSupport(languages: lists.languages, timeZones: lists.timeZones)
                    )
            )
            #expect(settings.capabilities.supported?.regions == nil)
            #expect(settings.capabilities.supported?.languageRegions == nil)
        }
    }

    @Test("A failing list read still returns the settings, without supported")
    func failingSupportedReadKeepsSettings() async throws {
        let executor = AndroidEnvironmentCommandExecutor(shellOutputs: [
            AndroidEmulatorToolsProvider.regionalReadScript:
                Self.readOutput(autoZone: "1", autoTime: "1", zone: "UTC", epoch: 1_700_000_000),
        ])
        try await withRegionalFixture(locales: ["en-GB"], supportedLists: nil) { fixture in
            let toolbox = try TrailToolbox(providers: [Self.provider(executor: executor)])
            let settings = try await toolbox.regionalSettings(using: fixture.handle.access).settings
            #expect(settings.languages == ["en-GB"])
            #expect(settings.capabilities.supported == nil)
        }
    }

    @Test("A language change goes to the Runner only, a zone change to the shell only, both apply live")
    func appliesChanges() async throws {
        let executor = AndroidEnvironmentCommandExecutor(shellOutputs: [
            AndroidEmulatorToolsProvider.regionalReadScript:
                Self.readOutput(autoZone: "1", autoTime: "1", zone: "UTC", epoch: 1_700_000_000),
        ])
        try await withRegionalFixture(locales: ["en-US"]) { fixture in
            let toolbox = try TrailToolbox(providers: [Self.provider(executor: executor)])
            let result = try await toolbox.applyRegionalChanges(
                RegionalChanges(languages: ["pt-BR", "en-US"], timeZone: .identifier("America/Sao_Paulo")),
                using: fixture.handle.access
            )
            #expect(await fixture.connection.writes() == [["pt-BR", "en-US"]])
            let writes = await executor.recordedArguments().compactMap { $0.count == 4 ? $0[3] : nil }
                .filter { $0.hasPrefix("settings put") }
            #expect(writes == ["settings put global auto_time_zone 0 && cmd alarm set-timezone 'America/Sao_Paulo'"])
            #expect(result.effect.isImmediate)
            #expect(result.receipt.restartedHomeScreen == false)
            #expect(result.settings.languages == ["pt-BR", "en-US"])
        }
    }

    @Test("A region on its own is refused and nothing is written")
    func refusesRegionAlone() async throws {
        let executor = AndroidEnvironmentCommandExecutor(shellOutputs: [
            AndroidEmulatorToolsProvider.regionalReadScript:
                Self.readOutput(autoZone: "1", autoTime: "1", zone: "UTC", epoch: 1),
        ])
        try await withRegionalFixture(locales: ["en-US"]) { fixture in
            let toolbox = try TrailToolbox(providers: [Self.provider(executor: executor)])
            await #expect(throws: TrailError.self) {
                _ = try await toolbox.applyRegionalChanges(
                    RegionalChanges(region: "GB"),
                    using: fixture.handle.access
                )
            }
            #expect(await fixture.connection.writes().isEmpty)
        }
    }

    @Test("An invalid zone is refused before the shell sees a write")
    func invalidZoneNeverReachesShell() async throws {
        let executor = AndroidEnvironmentCommandExecutor(shellOutputs: [
            AndroidEmulatorToolsProvider.regionalReadScript:
                Self.readOutput(autoZone: "1", autoTime: "1", zone: "UTC", epoch: 1),
        ])
        try await withRegionalFixture(locales: ["en-US"]) { fixture in
            let toolbox = try TrailToolbox(providers: [Self.provider(executor: executor)])
            await #expect(throws: TrailError.self) {
                _ = try await toolbox.applyRegionalChanges(
                    RegionalChanges(timeZone: .identifier("Mars/Base")),
                    using: fixture.handle.access
                )
            }
            let shell = await executor.recordedArguments().compactMap { $0.count == 4 ? $0[3] : nil }
            #expect(!shell.contains { $0.hasPrefix("settings put") })
        }
    }
}

// MARK: - Fixture

actor RegionalProbeConnection: DeviceSessionConnection, AndroidRunnerRegionalToolsConnection {
    private var locales: [String]
    private var written: [[String]] = []
    private let regionalSupported: Bool
    private let supportedLists: AndroidRunnerRegionalSupported?

    /// `supportedLists == nil` makes `readSupportedRegional()` throw, like a Runner older than 1.26.
    init(
        locales: [String],
        regionalSupported: Bool = true,
        supportedLists: AndroidRunnerRegionalSupported? = nil
    ) {
        self.locales = locales
        self.regionalSupported = regionalSupported
        self.supportedLists = supportedLists
    }

    func supportsRegionalTools() -> Bool { regionalSupported }

    func ping() {}

    func shutdown() -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func readLocales() -> [String] { locales }

    func readSupportedRegional() throws -> AndroidRunnerRegionalSupported {
        guard let supportedLists else {
            throw TrailError(code: .capabilityUnavailable, message: "No supported lists.")
        }
        return supportedLists
    }

    func writeLocales(_ languages: [String]) -> [String] {
        written.append(languages)
        locales = languages
        return languages
    }

    func writes() -> [[String]] { written }
}

private struct RegionalProbeAdapter: SessionAdapter {
    let adapterID = "android-tools-regional-probe"
    let namespace = DeviceNamespace.androidEmulator
    let device: DeviceDescriptor
    let connection: RegionalProbeConnection

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Probe device not found.")
        }
        return device
    }

    func createSession(
        for _: DeviceDescriptor,
        token _: GenerationToken,
        policy _: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        connection
    }

    func recoverSessionAbsence(for _: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

struct RegionalSessionFixture {
    let runtime: RuntimeCoordinator
    let handle: SessionHandle
    let connection: RegionalProbeConnection
}

/// Opens a Session whose connection answers the Runner's language calls, closing it on every exit.
func withRegionalFixture(
    locales: [String],
    regionalSupported: Bool = true,
    supportedLists: AndroidRunnerRegionalSupported? = nil,
    _ body: (RegionalSessionFixture) async throws -> Void
) async throws {
    let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_9_API_36")
    let device = try DeviceDescriptor(
        deviceID: deviceID,
        platform: .android,
        environment: .emulator,
        name: "Pixel 9",
        runtime: "Android 16",
        observedState: .started,
        // The boot id the fake adb answers, so the instance fence matches.
        bootIdentity: "123e4567-e89b-42d3-a456-426614174000",
        sessionReadiness: .ready,
        observedMonotonicNanoseconds: 1
    )
    let connection = RegionalProbeConnection(
        locales: locales,
        regionalSupported: regionalSupported,
        supportedLists: supportedLists
    )
    let runtime = try RuntimeCoordinator(
        daemonBootID: "daemon-android-tools-regional",
        adapters: [RegionalProbeAdapter(device: device, connection: connection)]
    )
    let owner = try SessionOwnerRequest(
        clientKind: .test,
        clientInstanceID: "android-tools-regional",
        operation: "tools.regional",
        correlationID: "correlation-android-tools-regional"
    )
    let handle = try await runtime.openSession(deviceID: deviceID, owner: owner)
    let fixture = RegionalSessionFixture(runtime: runtime, handle: handle, connection: connection)
    try await closingOnExit({
        await handle.close()
        _ = await runtime.shutdown()
    }) { try await body(fixture) }
}
