import Foundation
import Testing
import TrailRuntime
@testable import TrailDaemon

struct DaemonSimulatorProfileStoreTests {
    @Test("A Trail that has never been told anything uses what its environment seeded")
    func seedsFromTheEnvironmentOnce() async {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonSimulatorProfileStore(
            dataDirectory: directory.url,
            seed: SimulatorProfileConfig(isSlimEnabled: true)
        )

        let config = await store.configuration()

        #expect(config.isSlimEnabled)
    }

    @Test("What a surface changes is on disk before the answer comes back")
    func persistsAcrossInstances() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonSimulatorProfileStore(dataDirectory: directory.url)

        _ = try await store.setSlim(enabled: true, forDevice: nil)
        _ = try await store.setFeature(
            SimulatorFeatureID("photos-library"),
            enabled: true,
            reason: "action:addmedia",
            forDevice: "SIM-A"
        )

        // A second daemon, the same answers.
        let reopened = DaemonSimulatorProfileStore(
            dataDirectory: directory.url,
            seed: SimulatorProfileConfig(isSlimEnabled: false)
        )
        let settings = await reopened.settings(forDevice: "SIM-A")

        #expect(settings.isSlimEnabled)
        #expect(settings.enabledFeatures == [SimulatorFeatureID("photos-library")])
        #expect(settings.enablementReasons.map(\.reason) == ["action:addmedia"])
    }

    @Test("A feature turned on for one device stays on for its next boot, and only for it")
    func enablementIsStickyPerDevice() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonSimulatorProfileStore(
            dataDirectory: directory.url,
            seed: SimulatorProfileConfig(isSlimEnabled: true)
        )

        _ = try await store.setFeature(
            SimulatorFeatureID("widgets-live-activities"),
            enabled: true,
            reason: "app:br.com.example",
            forDevice: "SIM-A"
        )

        #expect(await store.settings(forDevice: "SIM-A").enabledFeatures
            == [SimulatorFeatureID("widgets-live-activities")])
        #expect(await store.settings(forDevice: "SIM-B").enabledFeatures.isEmpty)
    }

    @Test("Turning a feature back off forgets why it had been turned on")
    func disablingForgetsTheReason() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonSimulatorProfileStore(dataDirectory: directory.url)
        let feature = SimulatorFeatureID("photos-library")
        _ = try await store.setFeature(feature, enabled: true, reason: "action:addmedia", forDevice: "SIM-A")

        let settings = try await store.setFeature(
            feature,
            enabled: false,
            reason: "user",
            forDevice: "SIM-A"
        )

        #expect(settings.enabledFeatures.isEmpty)
        #expect(settings.disabledFeatures == [feature])
        #expect(settings.enablementReasons.isEmpty)
    }

    @Test("Slim can be turned off for one device without touching the rest")
    func slimIsPerDeviceToo() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonSimulatorProfileStore(
            dataDirectory: directory.url,
            seed: SimulatorProfileConfig(isSlimEnabled: true)
        )

        _ = try await store.setSlim(enabled: false, forDevice: "SIM-A")

        #expect(!(await store.settings(forDevice: "SIM-A").isSlimEnabled))
        #expect(await store.settings(forDevice: "SIM-B").isSlimEnabled)
    }

    @Test("Resetting a device gives it back the global profile")
    func resetForgetsTheDeviceEntirely() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonSimulatorProfileStore(
            dataDirectory: directory.url,
            seed: SimulatorProfileConfig(isSlimEnabled: true)
        )
        _ = try await store.setSlim(enabled: false, forDevice: "SIM-A")

        let settings = try await store.resetDevice("SIM-A")

        #expect(settings.isSlimEnabled)
        #expect(settings.enabledFeatures.isEmpty)
    }

    @Test("Choosing a device's whole set replaces it, and answers the offers it covers")
    func deviceFeaturesReplaceTheWholeChoice() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonSimulatorProfileStore(dataDirectory: directory.url)
        let push = SimulatorFeatureID("push")
        let photos = SimulatorFeatureID("photos-library")
        try await store.raiseNotice(
            SimulatorFeatureNotice(feature: push, origin: .action("openurl")),
            forDevice: "SIM-A"
        )
        _ = try await store.setFeature(photos, enabled: true, reason: "earlier", forDevice: "SIM-A")

        let settings = try await store.setDeviceFeatures(
            slim: true,
            enabled: [push],
            reason: "every feature on",
            forDevice: "SIM-A"
        )

        #expect(settings.isSlimEnabled)
        #expect(settings.enabledFeatures == [push])
        #expect(settings.enablementReasons.map(\.reason) == ["every feature on"])
        #expect(await store.notices(forDevice: "SIM-A").isEmpty)
        // SIM-B keeps the global settings: none of SIM-A's features.
        #expect(await store.settings(forDevice: "SIM-B").enabledFeatures.isEmpty)
    }

    @Test("The wallpaper gallery goes with a device's wallpaper, stopped while it is off")
    func wallpaperGalleryFollowsWallpaper() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonSimulatorProfileStore(dataDirectory: directory.url)
        _ = try await store.setSlim(enabled: true, forDevice: nil)

        _ = try await store.setFeature(
            SimulatorProfileSettings.wallpaperFeature,
            enabled: true,
            reason: "user",
            forDevice: "SIM-A"
        )

        #expect(await store.settings(forDevice: "SIM-A").keepsWallpaperGallery)
        #expect(!(await store.settings(forDevice: "SIM-B").keepsWallpaperGallery))
    }

    @Test("The same offer is not made twice, and a feature already on is never offered")
    func noticesAreRaisedOnce() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonSimulatorProfileStore(dataDirectory: directory.url)
        let photos = SimulatorFeatureID("photos-library")
        let notice = SimulatorFeatureNotice(feature: photos, origin: .action("addmedia"))

        try await store.raiseNotice(notice, forDevice: "SIM-A")
        try await store.raiseNotice(notice, forDevice: "SIM-A")
        #expect(await store.notices(forDevice: "SIM-A").count == 1)

        _ = try await store.setFeature(photos, enabled: true, reason: "action:addmedia", forDevice: "SIM-A")
        #expect(await store.notices(forDevice: "SIM-A").isEmpty)

        try await store.raiseNotice(notice, forDevice: "SIM-A")
        #expect(await store.notices(forDevice: "SIM-A").isEmpty)
    }

    @Test("An offer can be dismissed without turning anything on")
    func noticesCanBeCleared() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonSimulatorProfileStore(dataDirectory: directory.url)
        let photos = SimulatorFeatureID("photos-library")
        try await store.raiseNotice(
            SimulatorFeatureNotice(feature: photos, origin: .action("addmedia")),
            forDevice: "SIM-A"
        )

        try await store.clearNotice(feature: photos, forDevice: "SIM-A")

        #expect(await store.notices(forDevice: "SIM-A").isEmpty)
        #expect(await store.settings(forDevice: "SIM-A").enabledFeatures.isEmpty)
    }

    @Test("A document Trail cannot read costs the defaults, not a boot")
    func unreadableDocumentFallsBackToTheSeed() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        try FileManager.default.createDirectory(at: directory.url, withIntermediateDirectories: true)
        let store = DaemonSimulatorProfileStore(
            dataDirectory: directory.url,
            seed: SimulatorProfileConfig(isSlimEnabled: true)
        )
        try Data("not json".utf8).write(to: await store.url)

        #expect(await store.configuration().isSlimEnabled)
    }

    @Test("Two surfaces changing different devices keep both edits")
    func concurrentEditsBothSurvive() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = DaemonSimulatorProfileStore(dataDirectory: directory.url)

        await withTaskGroup(of: Void.self) { group in
            for index in 0 ..< 8 {
                group.addTask {
                    _ = try? await store.setFeature(
                        SimulatorFeatureID("push"),
                        enabled: true,
                        reason: "action:\(index)",
                        forDevice: "SIM-\(index)"
                    )
                }
            }
        }

        let config = await store.configuration()
        #expect(config.devices.count == 8)
        #expect(config.devices.values.allSatisfy { $0.enabledFeatures == [SimulatorFeatureID("push")] })
    }
}

private struct TemporaryDirectory {
    let url: URL

    init() {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("trail-profile-store-\(UUID().uuidString)", isDirectory: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
