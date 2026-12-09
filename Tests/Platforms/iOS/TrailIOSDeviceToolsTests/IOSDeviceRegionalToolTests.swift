import Foundation
import Synchronization
import Testing
import TrailIOSDevice
import TrailRuntime
import TrailTools
@testable import TrailIOSDeviceTools

/// A scripted lockdown: writes land in `values` like the device accepting them.
private final class FakeRegionalLockdown: IOSDeviceRegionalServices, Sendable {
    private struct State: Sendable {
        var values: IOSDeviceRegionalValues
        var writes: [[String?]] = []
    }

    private let state: Mutex<State>

    init(language: String = "pt-BR", locale: String = "pt_BR", timeZone: String = "America/Sao_Paulo") {
        state = Mutex(State(
            values: IOSDeviceRegionalValues(
                language: language,
                locale: locale,
                timeZone: timeZone,
                supportedLocales: ["pt_BR", "pt_PT", "en_US", "en_GB", "en_BR"],
                supportedLanguages: ["pt-BR", "pt-PT", "en-US", "en", "it"]
            )
        ))
    }

    var writes: [[String?]] { state.withLock { $0.writes } }
    var values: IOSDeviceRegionalValues { state.withLock { $0.values } }

    func readRegional() async throws -> IOSDeviceRegionalValues { state.withLock { $0.values } }

    func writeRegional(language: String?, locale: String?) async throws {
        state.withLock { state in
            state.writes.append([language, locale])
            state.values = IOSDeviceRegionalValues(
                language: language ?? state.values.language,
                locale: locale ?? state.values.locale,
                timeZone: state.values.timeZone,
                supportedLocales: state.values.supportedLocales,
                supportedLanguages: state.values.supportedLanguages
            )
        }
    }
}

private let instant = IOSDeviceRegionalPacing(springBoardSettle: .zero)

@Suite("Regional on a physical iPhone")
struct IOSDeviceRegionalToolTests {
    private func current(_ lockdown: FakeRegionalLockdown) async throws -> RegionalSettings {
        try await IOSDeviceToolsProvider.readRegionalSettings(lockdown, now: Date(timeIntervalSince1970: 0))
    }

    @Test("Reading reports one language, the region of Locale and the zone in effect")
    func reads() async throws {
        let settings = try await current(FakeRegionalLockdown())
        #expect(settings.languages == ["pt-BR"])
        #expect(settings.region == "BR")
        #expect(settings.timeZone == .identifier("America/Sao_Paulo"))
        #expect(settings.effectiveTimeZone == "America/Sao_Paulo")
        #expect(settings.clock == .automatic)
        #expect(settings.capabilities.platform == .iOSDevice)
    }

    @Test("The iPhone's own lists become what the client offers: languages, and regions per language")
    func support() async throws {
        let settings = try await current(FakeRegionalLockdown())
        let support = try #require(settings.capabilities.supported)
        #expect(support.languages == ["pt-BR", "pt-PT", "en-US", "en", "it"])
        let regions = Dictionary(uniqueKeysWithValues: (support.languageRegions ?? []).map { ($0.language, $0.regions) })
        #expect(regions["pt"] == ["BR", "PT"])
        #expect(regions["en"]?.sorted() == ["BR", "GB", "US"])
        #expect(support.regions == ["BR", "GB", "PT", "US"])
        #expect(support.timeZones == nil)
    }

    @Test("The time zone of a physical iPhone is read only and no list of zones is offered")
    func timeZoneIsReadOnly() async throws {
        let settings = try await current(FakeRegionalLockdown())
        #expect(settings.capabilities.readOnlyFields == [.timeZone])
        #expect(settings.capabilities.supported?.timeZones == nil)
        #expect(settings.capabilities.supported?.languages != nil)
        for other in [RegionalCapabilities.iOSSimulator, .androidEmulator, .androidDevice] {
            #expect(other.readOnlyFields.isEmpty)
        }
    }

    @Test("A device with no time zone is a protocol mismatch, not a guess")
    func noZone() async throws {
        let lockdown = FakeRegionalLockdown()
        try await lockdown.writeRegional(language: nil, locale: nil)
        struct NoZone: IOSDeviceRegionalServices {
            func readRegional() async throws -> IOSDeviceRegionalValues {
                IOSDeviceRegionalValues(language: "pt-BR", locale: "pt_BR", timeZone: nil)
            }
            func writeRegional(language: String?, locale: String?) async throws {}
        }
        await #expect(throws: TrailError.self) {
            _ = try await IOSDeviceToolsProvider.readRegionalSettings(NoZone(), now: .now)
        }
    }

    @Test("A language change writes only Language, waits for SpringBoard and reports the restart")
    func language() async throws {
        let lockdown = FakeRegionalLockdown()
        let settings = try await current(lockdown)
        let outcome = try await IOSDeviceToolsProvider.applyRegional(
            RegionalChanges(languages: ["en-US"]), current: settings, services: lockdown, pacing: instant
        )
        #expect(outcome.restartedHomeScreen)
        #expect(lockdown.writes == [["en-US", nil]])
        #expect(lockdown.values.locale == "pt_BR")
    }

    @Test("A region change writes Locale from the current language and does not restart")
    func region() async throws {
        let lockdown = FakeRegionalLockdown()
        let settings = try await current(lockdown)
        let outcome = try await IOSDeviceToolsProvider.applyRegional(
            RegionalChanges(region: "PT"), current: settings, services: lockdown, pacing: instant
        )
        #expect(!outcome.restartedHomeScreen)
        #expect(lockdown.writes == [[nil, "pt_PT"]])
    }

    @Test("A region the device does not list with the language is refused before anything is written")
    func regionUnsupportedForLanguage() async throws {
        let lockdown = FakeRegionalLockdown()
        let settings = try await current(lockdown)
        let error = await #expect(throws: TrailError.self) {
            _ = try await IOSDeviceToolsProvider.applyRegional(
                RegionalChanges(region: "US"),
                current: settings, services: lockdown, pacing: instant
            )
        }
        #expect(error?.details.contains { $0.key == "reason" && $0.value == "ios_device_region_unsupported_for_language" } == true)
        #expect(lockdown.writes.isEmpty)
    }

    @Test("The preview refuses what the apply refuses: the same validation, from the lists in the settings read")
    func previewValidationMatchesApply() async throws {
        let lockdown = FakeRegionalLockdown()
        let settings = try await current(lockdown)
        let support = settings.capabilities.supported
        let provider = IOSDeviceToolsProvider.self
        let regionError = #expect(throws: TrailError.self) {
            _ = try provider.validateRegional(RegionalChanges(region: "US"), current: settings, support: support)
        }
        #expect(regionError?.details.contains { $0.key == "reason" && $0.value == "ios_device_region_unsupported_for_language" } == true)
        let languageError = #expect(throws: TrailError.self) {
            _ = try provider.validateRegional(RegionalChanges(languages: ["xx"]), current: settings, support: support)
        }
        #expect(languageError?.details.contains { $0.key == "reason" && $0.value == "ios_device_language_unsupported" } == true)
        for zone in [RegionalTimeZone.automatic, .identifier("America/New_York")] {
            let zoneError = #expect(throws: TrailError.self) {
                _ = try provider.validateRegional(RegionalChanges(timeZone: zone), current: settings, support: support)
            }
            #expect(zoneError?.details.contains { $0.key == "reason" && $0.value == "ios_device_time_zone_not_settable" } == true)
        }
        let accepted = try provider.validateRegional(RegionalChanges(region: "PT"), current: settings, support: support)
        #expect(accepted.locale == "pt_PT")
    }

    @Test("A language is written as the device lists it: the region is dropped when only the bare language is listed")
    func languageResolved() async throws {
        let lockdown = FakeRegionalLockdown()
        let settings = try await current(lockdown)
        _ = try await IOSDeviceToolsProvider.applyRegional(
            RegionalChanges(languages: ["it-IT"]), current: settings, services: lockdown, pacing: instant
        )
        #expect(lockdown.writes == [["it", nil]])
        #expect(try IOSDeviceToolsProvider.resolveLanguage("en-US", supported: ["en-US", "en"]) == "en-US")
        #expect(try IOSDeviceToolsProvider.resolveLanguage("zh-Hans-CN", supported: ["zh-Hans", "zh"]) == "zh-Hans")
        #expect(try IOSDeviceToolsProvider.resolveLanguage("xx-YY", supported: nil) == "xx-YY")
    }

    @Test("A language the device does not list is refused before anything is written")
    func languageUnsupported() async throws {
        let lockdown = FakeRegionalLockdown()
        let settings = try await current(lockdown)
        let error = await #expect(throws: TrailError.self) {
            _ = try await IOSDeviceToolsProvider.applyRegional(
                RegionalChanges(languages: ["tlh"]),
                current: settings, services: lockdown, pacing: instant
            )
        }
        #expect(error?.details.contains { $0.key == "reason" && $0.value == "ios_device_language_unsupported" } == true)
        #expect(lockdown.writes.isEmpty)
    }

    @Test("A language the device accepted but does not report is an unknown outcome, not a success")
    func languageNotReported() async throws {
        struct Stubborn: IOSDeviceRegionalServices {
            func readRegional() async throws -> IOSDeviceRegionalValues {
                IOSDeviceRegionalValues(language: "pt-BR", locale: "pt_BR", timeZone: "America/Sao_Paulo", supportedLocales: nil)
            }
            func writeRegional(language: String?, locale: String?) async throws {}
        }
        let settings = try await current(FakeRegionalLockdown())
        let error = await #expect(throws: TrailError.self) {
            _ = try await IOSDeviceToolsProvider.applyRegional(
                RegionalChanges(languages: ["en-US"]), current: settings, services: Stubborn(), pacing: instant
            )
        }
        #expect(error?.code == .actionOutcomeUnknown)
    }

    @Test("A language and a region together are one write")
    func both() async throws {
        let lockdown = FakeRegionalLockdown()
        let settings = try await current(lockdown)
        _ = try await IOSDeviceToolsProvider.applyRegional(
            RegionalChanges(languages: ["en-US"], region: "GB"), current: settings, services: lockdown, pacing: instant
        )
        #expect(lockdown.writes == [["en-US", "en_GB"]])
    }

    @Test("A time zone change is refused before the device is touched, alone or with a language or region")
    func timeZoneRefused() async throws {
        let lockdown = FakeRegionalLockdown()
        let settings = try await current(lockdown)
        let changes = [
            RegionalChanges(timeZone: .identifier("America/New_York")),
            RegionalChanges(timeZone: .automatic),
            RegionalChanges(languages: ["en-US"], timeZone: .identifier("America/New_York")),
            RegionalChanges(region: "PT", timeZone: .automatic),
        ]
        for change in changes {
            let error = await #expect(throws: TrailError.self) {
                _ = try await IOSDeviceToolsProvider.applyRegional(change, current: settings, services: lockdown, pacing: instant)
            }
            #expect(error?.code == .capabilityUnavailable)
            #expect(error?.details.contains { $0.key == "reason" && $0.value == "ios_device_time_zone_not_settable" } == true)
        }
        #expect(lockdown.writes.isEmpty)
    }

    @Test("More than one language is refused before the device is touched")
    func refused() async throws {
        let lockdown = FakeRegionalLockdown()
        let settings = try await current(lockdown)
        await #expect(throws: TrailError.self) {
            _ = try await IOSDeviceToolsProvider.applyRegional(
                RegionalChanges(languages: ["en-US", "pt-BR"]), current: settings, services: lockdown, pacing: instant
            )
        }
        #expect(lockdown.writes.isEmpty)
    }

    @Test("The lockdown JSON decodes values and maps failures")
    func json() throws {
        let ok = Data(#"{"ok":true,"values":{"Language":"pt-BR","Locale":null,"TimeZone":"UTC","SupportedLocales":["pt_BR"],"issues":["Locale: x"]},"error":null}"#.utf8)
        #expect(try IOSDeviceRegionalJSON.decodeValues(ok) == IOSDeviceRegionalValues(language: "pt-BR", locale: nil, timeZone: "UTC", supportedLocales: ["pt_BR"]))
        let locked = Data(#"{"ok":false,"values":null,"error":{"kind":"locked","message":"locked"}}"#.utf8)
        #expect(throws: IOSDeviceServiceFailure.refused("locked")) { try IOSDeviceRegionalJSON.decodeAck(locked) }
        let refused = Data(#"{"ok":false,"values":null,"error":{"kind":"refused","message":"SetProhibited"}}"#.utf8)
        #expect(throws: IOSDeviceServiceFailure.refused("SetProhibited")) { try IOSDeviceRegionalJSON.decodeAck(refused) }
        let gone = Data(#"{"ok":false,"values":null,"error":{"kind":"not_found","message":"gone"}}"#.utf8)
        #expect(throws: IOSDeviceServiceFailure.unavailable("gone")) { try IOSDeviceRegionalJSON.decodeAck(gone) }
    }
}
