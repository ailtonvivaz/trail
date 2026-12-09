import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct SimulatorFeatureCatalogTests {
    /// Jobs that are useless, or noisy, without another job of the same feature. Keeping each pair
    /// inside one feature is what makes "no reachable profile runs a consumer without its
    /// provider" true by construction: a feature is on or off as a whole.
    static let consumerProviderPairs: [(consumer: String, provider: String)] = [
        ("com.apple.chronod", "com.apple.navd"),
        ("com.apple.liveactivitiesd", "com.apple.chronod"),
        ("com.apple.assetsd.nebulad", "com.apple.assetsd"),
        ("com.apple.medialibraryd", "com.apple.assetsd"),
        ("com.apple.mediaanalysisd.service", "com.apple.mediaanalysisd"),
        ("com.apple.spotlightknowledged.updater", "com.apple.spotlightknowledged"),
        ("com.apple.fitcore.session", "com.apple.fitcore"),
        ("com.apple.contacts.postersyncd", "com.apple.contactsd"),
        ("com.apple.ids_simd", "com.apple.identityservicesd"),
    ]

    @Test("The shipped catalog loads from the build's own resources")
    func loadsBundledCatalog() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()

        #expect(catalog.version == 2)
        #expect(!catalog.features.isEmpty)
        #expect(catalog.supportsRuntimeBuild("24B114"))
        #expect(catalog.supportsRuntimeBuild("24B91014"))
        #expect(!catalog.supportsRuntimeBuild("24C1"))
    }

    @Test("No feature claims a label Trail may never touch")
    func excludesForbiddenAndOutOfCatalogLabels() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()

        let claimed = catalog.catalogedLabels.filter(catalog.isExcluded)

        #expect(claimed.sorted() == [])
    }

    @Test("The list follows the catalog order, and the eight hidden ones come after it")
    func listOrderAndHiddenFeatures() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()

        #expect(catalog.listedFeatures.map(\.id.rawValue) == [
            "push", "universal-links", "widgets-live-activities", "photos-library",
            "safari-browsing", "contacts", "calendar-reminders", "wallet-apple-pay",
            "tracking-transparency", "storekit", "health-home-fitness", "game-center",
            "icloud-sync", "apple-account", "maps-apple", "now-playing", "siri-intelligence",
            "spotlight", "keyboard-intelligence", "family-screen-time", "app-attest",
            "calling-callkit", "wallpaper",
        ])
        #expect(Set(catalog.features.filter(\.hidden).map(\.id.rawValue)) == [
            "telemetry-diagnostics", "system-extras", "photos-analysis", "continuity-connectivity",
            "mail-exchange", "messaging-facetime", "apple-apps-content", "region-assets",
        ])
        #expect(catalog.features.filter(\.isDeviceFeature).map(\.id.rawValue) == ["keyboard-intelligence", "wallpaper"])
    }

    @Test("Game Center's cloud saves are a feature of their own, and gamed is never touched")
    func gameCenterIsItsOwnFeature() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()

        #expect(catalog.feature(SimulatorFeatureID("game-center"))?.labels == ["com.apple.gamesaved"])
        #expect(catalog.feature(SimulatorFeatureID("apple-apps-content"))?.labels.contains("com.apple.gamesaved") == false)
        #expect(catalog.isExcluded("com.apple.gamed"))
        #expect(catalog.isExcluded("com.apple.DeviceConfigurationAgent"))
    }

    @Test("A feature carries its own providers, so no profile can run half of one")
    func featuresCarryTheirProviders() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()

        for pair in Self.consumerProviderPairs {
            let owners = catalog.features.filter { $0.labels.contains(pair.consumer) }
            #expect(!owners.isEmpty, "no feature owns \(pair.consumer)")
            for owner in owners {
                #expect(
                    owner.labels.contains(pair.provider),
                    "\(owner.id) has \(pair.consumer) without \(pair.provider)"
                )
            }
        }
    }

    @Test("Nothing turned on means every feature off")
    func nothingOnMeansEverythingOff() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()

        let resolution = catalog.resolve(SimulatorProfileRequest())

        #expect(Set(resolution.desiredDisabledLabels) == catalog.catalogedLabels)
        #expect(resolution.enabledFeatures == [])
    }

    @Test("Every listed feature on still leaves the hidden ones off")
    func allOnKeepsHiddenOff() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()
        let listed = Set(catalog.listedFeatures.map(\.id))

        let resolution = catalog.resolve(SimulatorProfileRequest(enabledFeatures: listed))

        #expect(resolution.desiredDisabledLabels.contains("com.apple.triald"))
        #expect(!resolution.desiredDisabledLabels.contains("com.apple.apsd"))
        #expect(Set(resolution.enabledFeatures) == listed)
    }

    @Test("A hidden feature cannot be turned on by asking for it")
    func hiddenFeaturesNeverTurnOn() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()

        let resolution = catalog.resolve(
            SimulatorProfileRequest(enabledFeatures: [SimulatorFeatureID("telemetry-diagnostics")])
        )

        #expect(resolution.desiredDisabledLabels.contains("com.apple.triald"))
        #expect(!resolution.enabledFeatures.contains(SimulatorFeatureID("telemetry-diagnostics")))
    }

    @Test("A label shared with an enabled feature stays loaded")
    func sharedLabelsStayLoaded() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()

        // mobileassetd belongs to keyboard-intelligence (on here) and to region-assets (hidden).
        let keyboard = catalog.resolve(
            SimulatorProfileRequest(enabledFeatures: [SimulatorFeatureID("keyboard-intelligence")])
        )
        #expect(!keyboard.desiredDisabledLabels.contains("com.apple.mobileassetd"))
        #expect(keyboard.desiredDisabledLabels.contains("com.apple.countryd"))

        // navd belongs to widgets-live-activities (off here) and to maps-apple (on).
        let maps = catalog.resolve(SimulatorProfileRequest(enabledFeatures: [SimulatorFeatureID("maps-apple")]))
        #expect(!maps.desiredDisabledLabels.contains("com.apple.navd"))
    }

    @Test("Turning a feature on also turns on what it depends on, and says so")
    func enablingAFeaturePullsItsDependencies() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()

        let resolution = catalog.resolve(
            SimulatorProfileRequest(enabledFeatures: [SimulatorFeatureID("widgets-live-activities")])
        )

        #expect(resolution.featuresForcedOnByDependency == [SimulatorFeatureID("wallpaper")])
        #expect(!resolution.desiredDisabledLabels.contains("com.apple.PosterBoard"))
        #expect(!resolution.desiredDisabledLabels.contains("com.apple.chronod"))
    }

    @Test("keepLabels wins over the profile")
    func keepLabelsStayLoaded() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()

        let resolution = catalog.resolve(
            SimulatorProfileRequest(keepLabels: ["com.apple.apsd"])
        )

        #expect(!resolution.desiredDisabledLabels.contains("com.apple.apsd"))
    }

    @Test("A label this runtime has no job for is dropped and reported")
    func labelsAbsentFromTheRuntimeAreReported() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()
        let available = catalog.catalogedLabels.subtracting(["com.apple.apsd"])

        let resolution = catalog.resolve(
            SimulatorProfileRequest(),
            availableLabels: available
        )

        #expect(resolution.missingInRuntime == ["com.apple.apsd"])
        #expect(!resolution.desiredDisabledLabels.contains("com.apple.apsd"))
    }

    @Test("A feature identifier the catalog does not know is reported, not applied")
    func unknownFeaturesAreReported() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()

        let resolution = catalog.resolve(
            SimulatorProfileRequest(enabledFeatures: [SimulatorFeatureID("time-travel")])
        )

        #expect(resolution.unknownFeatures == [SimulatorFeatureID("time-travel")])
        #expect(!resolution.enabledFeatures.contains(SimulatorFeatureID("time-travel")))
    }

    @Test("A feature turned off by hand beats one turned on")
    func disablingByHandWins() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()
        let push = SimulatorFeatureID("push")

        let resolution = catalog.resolve(
            SimulatorProfileRequest(enabledFeatures: [push], disabledFeatures: [push])
        )

        #expect(resolution.desiredDisabledLabels.contains("com.apple.apsd"))
        #expect(resolution.disabledFeatures.contains(push))
    }

    @Test("A malformed catalog fails as a Trail error, never as a trap")
    func malformedCatalogThrows() {
        #expect(throws: (any Error).self) {
            try SimulatorFeatureCatalog.decode(Data("{\"version\": 1}".utf8))
        }
    }
    /// Trail reads the screen through accessibility and drives it through the Runner. A profile
    /// that could switch one of those off would take Trail's own legs out, and the person would
    /// see an empty tree with no way to tell why. These labels are never a feature's to turn off,
    /// and `isExcluded` refuses them even if a future catalog lists one by mistake.
    @Test("What Trail itself runs on is never a profile's to turn off")
    func theServicesTrailDependsOnAreOutOfReach() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()
        let needed = [
            // Reading the screen.
            "com.apple.AccessibilityUIServer",
            "com.apple.accessibility.axassetsd",
            "com.apple.accessibility.axremoted",
            "com.apple.accessibility.heard",
            "com.apple.accessibility.axAuditDaemon.deviceservice",
            "com.apple.assistivetouchd",
            // Driving it, and everything the Runner needs to exist at all.
            "com.apple.testmanagerd",
            "com.apple.SpringBoard",
            "com.apple.runningboardd",
            "com.apple.installd",
            "com.apple.mobile.installd",
            "com.apple.lsd",
            "com.apple.notifyd",
            "com.apple.distnoted",
            "com.apple.distnoted.xpc.daemon",
            "com.apple.pasteboard.pasted",
            "com.apple.tccd",
            "com.apple.CoreSimulatorBridge",
        ]

        for label in needed {
            #expect(catalog.isExcluded(label), "\(label) must stay out of every profile")
            #expect(
                !catalog.catalogedLabels.contains(label),
                "\(label) is claimed by a feature, which would let a profile turn it off"
            )
        }

        // The whole accessibility family, not just the ones named above.
        #expect(catalog.isExcluded("com.apple.accessibility.anything-added-later"))
        #expect(catalog.catalogedLabels.allSatisfy { !$0.hasPrefix("com.apple.accessibility.") })
    }
}
