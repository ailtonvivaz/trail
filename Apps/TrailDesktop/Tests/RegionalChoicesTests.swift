import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Regional choices: what the pickers offer")
struct RegionalChoicesTests {
    /// What a physical iPhone lists: its languages, and the regions of each one.
    private let iPhone = RegionalSupport(
        languages: ["en", "it", "pt-BR", "zh-Hans"],
        regions: ["BR", "CH", "CN", "IT", "PT", "US"],
        languageRegions: [
            RegionalLanguageRegions(language: "en", regions: ["US"]),
            RegionalLanguageRegions(language: "it", regions: ["IT", "CH"]),
            RegionalLanguageRegions(language: "pt", regions: ["BR", "PT"]),
            RegionalLanguageRegions(language: "zh-Hans", regions: ["CN"]),
        ]
    )

    @Test("The languages are the device's own, plus the current one when the device does not list it")
    func languagesComeFromTheDevice() {
        #expect(Set(RegionalChoices.languages(including: "it", supported: iPhone)) == ["en", "it", "pt-BR", "zh-Hans"])
        #expect(RegionalChoices.languages(including: "fr", supported: iPhone).contains("fr"))
        // A device that lists nothing gets the common set.
        #expect(RegionalChoices.languages(including: "en-US", supported: nil).contains("ja-JP"))
    }

    @Test("A language offers only the regions the device lists for it")
    func regionsFollowTheLanguage() {
        #expect(Set(RegionalChoices.regions(including: "IT", language: "it", supported: iPhone)) == ["IT", "CH"])
        // `pt-BR` is keyed `pt` on the device; `zh-Hans-CN` is keyed `zh-Hans`.
        #expect(Set(RegionalChoices.regions(including: nil, language: "pt-BR", supported: iPhone)) == ["BR", "PT"])
        #expect(Set(RegionalChoices.regions(including: nil, language: "zh-Hans-CN", supported: iPhone)) == ["CN"])
    }

    @Test("The current region stays offered when the language does not list it")
    func currentRegionIsKept() {
        #expect(Set(RegionalChoices.regions(including: "BR", language: "it", supported: iPhone)) == ["IT", "CH", "BR"])
    }

    @Test("A language the device has no pairs for falls back to every region it lists; no list at all, to the world")
    func fallbacks() {
        #expect(Set(RegionalChoices.regions(including: nil, language: "fr", supported: iPhone))
            == ["BR", "CH", "CN", "IT", "PT", "US"])
        #expect(RegionalChoices.regions(including: nil, language: "fr", supported: nil).count > 100)
    }

    @Test("The time zones are the device's own when it lists them")
    func timeZonesComeFromTheDevice() {
        let android = RegionalSupport(timeZones: ["America/Sao_Paulo", "Europe/Rome"])
        #expect(RegionalChoices.timeZones(including: "Asia/Tokyo", supported: android)
            == ["America/Sao_Paulo", "Asia/Tokyo", "Europe/Rome"])
    }
}
