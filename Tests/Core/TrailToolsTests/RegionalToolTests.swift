import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailTools

@Suite("Trail Tools Regional")
struct RegionalToolTests {
    // MARK: - Normalization

    @Test("Languages normalize to canonical BCP 47")
    func languageNormalization() throws {
        #expect(try RegionalValidation.normalizedLanguage("pt_br") == "pt-BR")
        #expect(try RegionalValidation.normalizedLanguage("zh-hans-cn") == "zh-Hans-CN")
        #expect(try RegionalValidation.normalizedLanguage("en") == "en")
        #expect(try RegionalValidation.normalizedLanguage("es-419") == "es-419")
        for invalid in ["", "xx-YY", "en-US-x-private", "pt-BR-u-ca-buddhist", "123"] {
            #expect(throws: TrailError.self, "\(invalid)") { try RegionalValidation.normalizedLanguage(invalid) }
        }
    }

    @Test("Regions and time zones are checked against the system's lists")
    func regionAndTimeZone() throws {
        #expect(try RegionalValidation.normalizedRegion("br") == "BR")
        #expect(try RegionalValidation.normalizedRegion("419") == "419")
        #expect(throws: TrailError.self) { try RegionalValidation.normalizedRegion("XQ") }
        #expect(try RegionalValidation.validatedTimeZone("America/Sao_Paulo") == "America/Sao_Paulo")
        #expect(try RegionalValidation.validatedTimeZone("UTC") == "UTC")
        #expect(throws: TrailError.self) { try RegionalValidation.validatedTimeZone("Mars/Base") }
        #expect(throws: TrailError.self) { try RegionalValidation.validatedTimeZone(" ") }
    }

    @Test("iOS AppleLocale joins the language with the region, and back")
    func appleLocale() {
        #expect(RegionalValidation.appleLocale(language: "pt-BR", region: "PT") == "pt_PT")
        #expect(RegionalValidation.appleLocale(language: "pt-BR", region: nil) == "pt_BR")
        #expect(RegionalValidation.appleLocale(language: "zh-Hans-CN", region: nil) == "zh-Hans_CN")
        #expect(RegionalValidation.appleLocale(language: "en", region: nil) == "en")
        #expect(RegionalValidation.region(fromAppleLocale: "pt_BR") == "BR")
        #expect(RegionalValidation.region(fromAppleLocale: "en_US@rg=gbzzzz") == "US")
        #expect(RegionalValidation.region(fromAppleLocale: "zh-Hans_CN") == "CN")
        #expect(RegionalValidation.region(fromAppleLocale: "pt") == nil)
    }

    // MARK: - Validation against capabilities

    @Test("A change set is validated against what the platform takes")
    func validation() throws {
        let iOS = RegionalCapabilities.iOSSimulator
        let android = RegionalCapabilities.androidEmulator

        #expect(throws: TrailError.self) { try RegionalValidation.validated(RegionalChanges(), for: iOS) }
        #expect(throws: TrailError.self) {
            try RegionalValidation.validated(RegionalChanges(languages: []), for: iOS)
        }
        #expect(throws: TrailError.self) {
            try RegionalValidation.validated(RegionalChanges(languages: ["pt-BR", "pt_br"]), for: iOS)
        }

        let androidRegion = Self.error { try RegionalValidation.validated(RegionalChanges(region: "BR"), for: android) }
        #expect(androidRegion?.code == .capabilityUnavailable)

        let appTime = try RegionalClock(mode: .application, customTime: Date(timeIntervalSince1970: 0))
        let iOSAppTime = Self.error { try RegionalValidation.validated(RegionalChanges(clock: appTime), for: iOS) }
        #expect(iOSAppTime?.code == .capabilityUnavailable)

        let normalized = try RegionalValidation.validated(
            RegionalChanges(languages: ["pt_br", "en"], region: "br", timeZone: .identifier("Asia/Tokyo")),
            for: iOS
        )
        #expect(normalized == RegionalChanges(languages: ["pt-BR", "en"], region: "BR", timeZone: .identifier("Asia/Tokyo")))
    }

    @Test("A physical Android device takes a manual time and a zone, like the emulator")
    func physicalAndroidTime() throws {
        let device = RegionalCapabilities.androidDevice
        let manual = try RegionalClock(mode: .manual, customTime: Date(timeIntervalSince1970: 0))
        #expect(try RegionalValidation.validated(RegionalChanges(clock: manual), for: device) == RegionalChanges(clock: manual))
        let statusBar = try RegionalClock(mode: .statusBar, customTime: Date(timeIntervalSince1970: 0))
        #expect(Self.error { try RegionalValidation.validated(RegionalChanges(clock: statusBar), for: device) }?.code
            == .capabilityUnavailable)
        let zone = try RegionalValidation.validated(RegionalChanges(timeZone: .identifier("Asia/Tokyo")), for: device)
        #expect(zone == RegionalChanges(timeZone: .identifier("Asia/Tokyo")))
        #expect(device.platform == .androidDevice)
    }

    @Test("A custom time is required exactly when the mode is not automatic")
    func clockInvariants() throws {
        #expect(throws: TrailError.self) { try RegionalClock(mode: .statusBar) }
        #expect(throws: TrailError.self) { try RegionalClock(mode: .automatic, customTime: Date()) }
        #expect(try RegionalClock(mode: .automatic) == .automatic)

        let decoded = Data(#"{"mode":"manual"}"#.utf8)
        #expect(throws: TrailError.self) { try JSONDecoder().decode(RegionalClock.self, from: decoded) }
    }

    @Test("A time zone encodes as automatic or an identifier")
    func timeZoneCoding() throws {
        for zone in [RegionalTimeZone.automatic, .identifier("Europe/Lisbon")] {
            let data = try JSONEncoder().encode(zone)
            #expect(try JSONDecoder().decode(RegionalTimeZone.self, from: data) == zone)
        }
        #expect(throws: TrailError.self) { try JSONDecoder().decode(RegionalTimeZone.self, from: Data("{}".utf8)) }
    }

    // MARK: - Effect

    @Test("iOS restarts the home screen for language, region and time zone; the app for its own time")
    func iOSEffect() throws {
        let current = Self.settings(capabilities: .iOSSimulator)
        let restart = RegionalEffect(restartsHomeScreen: true, relaunchesApplication: true)
        #expect(RegionalEffect.predict(current: current, changes: RegionalChanges(languages: ["en-US"])) == restart)
        #expect(RegionalEffect.predict(current: current, changes: RegionalChanges(region: "PT")) == restart)
        #expect(RegionalEffect.predict(current: current, changes: RegionalChanges(timeZone: .identifier("Asia/Tokyo"))) == restart)
        // Unchanged values count for nothing.
        #expect(RegionalEffect.predict(current: current, changes: RegionalChanges(languages: ["pt-BR"], region: "BR")) == .immediate)

        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let statusBar = try RegionalClock(mode: .statusBar, customTime: time)
        #expect(RegionalEffect.predict(current: current, changes: RegionalChanges(clock: statusBar)) == .immediate)
        let inApp = try RegionalClock(mode: .application, customTime: time)
        #expect(
            RegionalEffect.predict(current: current, changes: RegionalChanges(clock: inApp))
                == RegionalEffect(restartsHomeScreen: false, relaunchesApplication: true)
        )
        let fromApp = Self.settings(capabilities: .iOSSimulator, clock: inApp)
        #expect(
            RegionalEffect.predict(current: fromApp, changes: RegionalChanges(clock: .automatic))
                == RegionalEffect(restartsHomeScreen: false, relaunchesApplication: true)
        )
    }

    @Test("Android applies everything live")
    func androidEffect() throws {
        let current = Self.settings(capabilities: .androidEmulator)
        let manual = try RegionalClock(mode: .manual, customTime: Date(timeIntervalSince1970: 0))
        let changes = RegionalChanges(languages: ["en-US"], timeZone: .identifier("Asia/Tokyo"), clock: manual)
        #expect(RegionalEffect.predict(current: current, changes: changes) == .immediate)
    }

    // MARK: - Toolbox

    @Test("Applying runs one ordered mutation with only what differs, then reads back")
    func applyRunsOnlyChanges() async throws {
        let fixture = try Self.makeFixture(nativeID: "regional-apply")
        let provider = FakeRegionalProvider(settings: Self.settings(capabilities: .iOSSimulator))
        let toolbox = try TrailToolbox(providers: [provider])

        let result = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("apply")
        ) { access in
            try await toolbox.applyRegionalChanges(
                RegionalChanges(languages: ["en_us"], region: "BR", timeZone: .identifier("Asia/Tokyo")),
                using: access
            )
        }

        #expect(provider.applied == [RegionalChanges(languages: ["en-US"], timeZone: .identifier("Asia/Tokyo"))])
        #expect(result.settings.languages == ["en-US"])
        #expect(result.settings.timeZone == .identifier("Asia/Tokyo"))
        #expect(result.receipt.restartedHomeScreen)
        #expect(result.deviceID == fixture.device.deviceID)
    }

    @Test("A preview says what differs and its effect, and touches nothing")
    func previewTouchesNothing() async throws {
        let fixture = try Self.makeFixture(nativeID: "regional-preview")
        let provider = FakeRegionalProvider(settings: Self.settings(capabilities: .iOSSimulator))
        let toolbox = try TrailToolbox(providers: [provider])

        let result = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("preview")
        ) { access in
            try await toolbox.previewRegionalChanges(
                RegionalChanges(languages: ["en_us"], region: "BR"),
                using: access
            )
        }

        #expect(provider.applied.isEmpty)
        #expect(result.pending == RegionalChanges(languages: ["en-US"]))
        #expect(result.effect == RegionalEffect(restartsHomeScreen: true, relaunchesApplication: true))
        #expect(result.settings.languages == ["pt-BR"])
    }

    @Test("Applying reports what differed and the predicted effect")
    func applyReportsPendingAndEffect() async throws {
        let fixture = try Self.makeFixture(nativeID: "regional-apply-effect")
        let provider = FakeRegionalProvider(settings: Self.settings(capabilities: .iOSSimulator))
        let toolbox = try TrailToolbox(providers: [provider])

        let result = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("apply-effect")
        ) { access in
            try await toolbox.applyRegionalChanges(RegionalChanges(timeZone: .identifier("Asia/Tokyo")), using: access)
        }

        #expect(result.pending == RegionalChanges(timeZone: .identifier("Asia/Tokyo")))
        #expect(result.effect.restartsHomeScreen)
    }

    @Test("A change set equal to the device touches nothing")
    func unchangedTouchesNothing() async throws {
        let fixture = try Self.makeFixture(nativeID: "regional-noop")
        let provider = FakeRegionalProvider(settings: Self.settings(capabilities: .iOSSimulator))
        let toolbox = try TrailToolbox(providers: [provider])

        let result = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("noop")
        ) { access in
            try await toolbox.applyRegionalChanges(RegionalChanges(languages: ["pt-BR"], region: "br"), using: access)
        }

        #expect(provider.applied.isEmpty)
        #expect(result.receipt == .immediate)
    }

    @Test("Invalid values never reach the provider")
    func invalidNeverReachesProvider() async throws {
        let fixture = try Self.makeFixture(nativeID: "regional-invalid")
        let provider = FakeRegionalProvider(settings: Self.settings(capabilities: .iOSSimulator))
        let toolbox = try TrailToolbox(providers: [provider])

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("invalid")
            ) { access in
                try await toolbox.applyRegionalChanges(RegionalChanges(timeZone: .identifier("Mars/Base")), using: access)
            }
        }
        #expect(error.code == .invalidArgument)
        #expect(provider.applied.isEmpty)
    }

    @Test("A provider without regional support is reported as unavailable")
    func missingCapability() async throws {
        let fixture = try Self.makeFixture(nativeID: "regional-missing")
        let toolbox = try TrailToolbox(providers: [PlainProvider()])

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("missing")
            ) { access in
                try await toolbox.regionalSettings(using: access)
            }
        }
        #expect(error.code == .capabilityUnavailable)
        #expect(error.details.contains(.init(key: "capability", value: "regional")))
    }

    // MARK: - Fixture

    static func settings(
        capabilities: RegionalCapabilities,
        clock: RegionalClock = .automatic
    ) -> RegionalSettings {
        RegionalSettings(
            languages: ["pt-BR"],
            region: "BR",
            timeZone: .automatic,
            effectiveTimeZone: "America/Sao_Paulo",
            clock: clock,
            deviceTime: Date(timeIntervalSince1970: 1_790_000_000),
            capabilities: capabilities
        )
    }

    private static func error(_ operation: () throws -> some Any) -> TrailError? {
        do {
            _ = try operation()
            return nil
        } catch {
            return error as? TrailError
        }
    }

    private struct Fixture {
        let device: DeviceDescriptor
        let runtime: RuntimeCoordinator
    }

    private static func makeFixture(nativeID: String) throws -> Fixture {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID)
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "iPhone \(nativeID)",
            runtime: "iOS",
            observedState: .started,
            bootIdentity: "boot-\(nativeID)",
            observedMonotonicNanoseconds: 1
        )
        return Fixture(
            device: device,
            runtime: try RuntimeCoordinator(
                daemonBootID: "daemon-\(nativeID)",
                adapters: [FakeSessionAdapter(devices: [device])],
                clock: FakeRuntimeClock(),
                idGenerator: FakeIDGenerator(),
                lifecycleSink: NoopRuntimeLifecycleEventSink()
            )
        )
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "regional-tests",
            operation: "tools.regional",
            correlationID: suffix
        )
    }

    private static func captureTrailError<Result: Sendable>(
        _ operation: @Sendable () async throws -> Result
    ) async -> TrailError {
        do {
            _ = try await operation()
            return TrailError(code: .internal, message: "Expected the operation to fail.")
        } catch let error as TrailError {
            return error
        } catch {
            return TrailError(code: .internal, message: "Expected TrailError, received \(error).")
        }
    }
}

private struct PlainProvider: ToolProvider {
    let providerID = "plain-tools"
    let namespace = DeviceNamespace.iOSSimulator

    func capabilities(for _: ToolSessionContext) async throws -> [ToolCapabilityAvailability] { [] }
}

/// Keeps the settings in memory; applying changes them and records what arrived.
private final class FakeRegionalProvider: RegionalToolProvider, Sendable {
    let providerID = "fake-regional"
    let namespace = DeviceNamespace.iOSSimulator
    private let state: Mutex<(settings: RegionalSettings, applied: [RegionalChanges])>

    init(settings: RegionalSettings) {
        state = Mutex((settings, []))
    }

    var applied: [RegionalChanges] { state.withLock { $0.applied } }

    func capabilities(for _: ToolSessionContext) async throws -> [ToolCapabilityAvailability] { [] }

    func regionalSettings(for _: ToolSessionContext) async throws -> RegionalSettings {
        state.withLock { $0.settings }
    }

    func applyRegionalChanges(
        _ changes: RegionalChanges,
        current: RegionalSettings,
        for _: ToolSessionContext
    ) async throws -> RegionalProviderOutcome {
        let effect = RegionalEffect.predict(current: current, changes: changes)
        state.withLock { state in
            state.applied.append(changes)
            let old = state.settings
            state.settings = RegionalSettings(
                languages: changes.languages ?? old.languages,
                region: changes.region ?? old.region,
                timeZone: changes.timeZone ?? old.timeZone,
                effectiveTimeZone: old.effectiveTimeZone,
                clock: changes.clock ?? old.clock,
                deviceTime: old.deviceTime,
                capabilities: old.capabilities
            )
        }
        return RegionalProviderOutcome(restartedHomeScreen: effect.restartsHomeScreen)
    }
}
