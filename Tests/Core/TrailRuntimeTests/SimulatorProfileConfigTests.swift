import Foundation
import Testing
import TrailRuntime

struct SimulatorProfileConfigTests {
    @Test("A device with nothing of its own follows the global profile")
    func deviceInheritsTheGlobalProfile() {
        let config = SimulatorProfileConfig(isSlimEnabled: true)

        let settings = config.settings(forDevice: "SIM-A")

        #expect(settings.isSlimEnabled)
        #expect(settings.enabledFeatures.isEmpty)
        #expect(!settings.keepsWallpaperGallery)
    }

    @Test("A device's own say wins over the global one")
    func deviceOverridesTheGlobalProfile() {
        var config = SimulatorProfileConfig(isSlimEnabled: true)
        config.devices["SIM-A"] = SimulatorProfileDeviceConfig(isSlimEnabled: false)

        let settings = config.settings(forDevice: "SIM-A")

        #expect(!settings.isSlimEnabled)
        #expect(settings.keepsWallpaperGallery)
        #expect(config.settings(forDevice: "SIM-B").isSlimEnabled)
    }

    @Test("The wallpaper gallery goes with the wallpaper feature")
    func galleryFollowsWallpaper() {
        var config = SimulatorProfileConfig(isSlimEnabled: true)
        #expect(!config.settings(forDevice: "SIM-A").keepsWallpaperGallery)
        config.devices["SIM-A"] = SimulatorProfileDeviceConfig(enabledFeatures: [SimulatorProfileSettings.wallpaperFeature])
        #expect(config.settings(forDevice: "SIM-A").keepsWallpaperGallery)
        #expect(SimulatorProfileConfig(isSlimEnabled: false).settings(forDevice: "SIM-B").keepsWallpaperGallery)
    }

    @Test("A feature turned on for a device beats a global disable")
    func deviceEnablementBeatsAGlobalDisable() {
        var config = SimulatorProfileConfig(
            isSlimEnabled: true,
            disabledFeatures: [SimulatorFeatureID("photos-library")]
        )
        config.devices["SIM-A"] = SimulatorProfileDeviceConfig(
            enabledFeatures: [SimulatorFeatureID("photos-library")]
        )

        let settings = config.settings(forDevice: "SIM-A")

        #expect(settings.enabledFeatures == [SimulatorFeatureID("photos-library")])
        #expect(settings.disabledFeatures.isEmpty)
        #expect(config.settings(forDevice: "SIM-B").disabledFeatures
            == [SimulatorFeatureID("photos-library")])
    }

    @Test("Kept labels add up: the global ones and the device's own")
    func keepLabelsAccumulate() {
        var config = SimulatorProfileConfig(keepLabels: ["com.apple.apsd"])
        config.devices["SIM-A"] = SimulatorProfileDeviceConfig(keepLabels: ["com.apple.triald"])

        #expect(config.settings(forDevice: "SIM-A").keepLabels
            == ["com.apple.apsd", "com.apple.triald"])
    }

    @Test("Why someone turned a feature on travels with the device's settings")
    func enablementReasonsTravel() {
        var config = SimulatorProfileConfig(isSlimEnabled: true)
        config.devices["SIM-A"] = SimulatorProfileDeviceConfig(
            enabledFeatures: [SimulatorFeatureID("photos-library")],
            enablementReasons: [
                SimulatorFeatureEnablement(
                    feature: SimulatorFeatureID("photos-library"),
                    reason: "action:addmedia"
                ),
            ]
        )

        let settings = config.settings(forDevice: "SIM-A")

        #expect(settings.enablementReasons.map(\.reason) == ["action:addmedia"])
    }

    @Test("Trail's own default slims every Simulator it boots")
    func theDefaultIsSlim() throws {
        #expect(SimulatorProfileConfig.default.isSlimEnabled)
        #expect(SimulatorProfileConfig.default.settings(forDevice: "SIM-A").isSlimEnabled)
        // A config saved before the key existed reads as the default too.
        let empty = try JSONDecoder().decode(SimulatorProfileConfig.self, from: Data("{}".utf8))
        #expect(empty.isSlimEnabled)
    }

    @Test("A config written by this Trail reads back the same")
    func roundTripsThroughJSON() throws {
        var config = SimulatorProfileConfig(isSlimEnabled: true)
        config.devices["SIM-A"] = SimulatorProfileDeviceConfig(
            enabledFeatures: [SimulatorFeatureID("push")],
            notices: [
                SimulatorFeatureNotice(
                    feature: SimulatorFeatureID("photos-library"),
                    origin: .action("addmedia"),
                    raisedAt: Date(timeIntervalSince1970: 1_790_000_000)
                ),
            ]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let decoded = try decoder.decode(
            SimulatorProfileConfig.self,
            from: encoder.encode(config)
        )

        #expect(decoded == config)
    }

    @Test("A config written when profiles had presets still reads, without them")
    func readsAnOlderDocument() throws {
        let json = #"{"isSlimEnabled": true, "preset": "lean", "devices": {"SIM-A": {"preset": "minimal"}}}"#

        let config = try JSONDecoder().decode(SimulatorProfileConfig.self, from: Data(json.utf8))

        #expect(config.isSlimEnabled)
        #expect(config.settings(forDevice: "SIM-A").isSlimEnabled)
        #expect(!config.settings(forDevice: "SIM-A").keepsWallpaperGallery)
    }

    @Test("A platform this mechanism does not cover says stock out loud")
    func unmanagedIsExplicitlyStock() {
        #expect(SimulatorProfileState.unmanaged.condition == .stock)
        #expect(SimulatorProfileState.unmanaged.desiredDisabled.isEmpty)
    }

    @Test("A read-only config refuses a change instead of pretending to keep it")
    func staticConfigurationRefusesWrites() async throws {
        let configuration = StaticSimulatorProfileConfiguration(
            SimulatorProfileConfig(isSlimEnabled: true)
        )

        #expect(await configuration.settings(forDevice: "SIM-A").isSlimEnabled)
        await #expect(throws: TrailError.self) {
            try await configuration.setSlim(enabled: false, forDevice: nil)
        }
    }
}
