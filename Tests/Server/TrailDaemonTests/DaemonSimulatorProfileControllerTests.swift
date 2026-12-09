import Foundation
import Testing
import TrailRuntime
@testable import TrailDaemon

struct DaemonSimulatorProfileControllerTests {
    @Test("Without a device, the answer is the global profile and nothing else")
    func globalReportHasNoDevice() async throws {
        let world = try World()
        defer { world.remove() }

        let report = await world.controller.report(deviceID: nil)

        #expect(report.deviceID == nil)
        #expect(report.settings == nil)
        #expect(report.state == nil)
        #expect(report.notices.isEmpty)
    }

    @Test("A device's answer carries its settings, what it is running and its pending offers")
    func deviceReportCarriesEverything() async throws {
        let world = try World()
        defer { world.remove() }
        _ = try await world.store.setSlim(enabled: true, forDevice: nil)
        try await world.store.raiseNotice(
            SimulatorFeatureNotice(
                feature: SimulatorFeatureID("photos-library"),
                origin: .action("add-media")
            ),
            forDevice: World.udid
        )

        let report = await world.controller.report(deviceID: world.deviceID)

        #expect(report.settings?.isSlimEnabled == true)
        #expect(report.state?.condition == .slim)
        #expect(report.notices.map(\.feature) == [SimulatorFeatureID("photos-library")])
    }

    @Test("Turning slimming off for one device leaves the others alone")
    func slimIsPerDevice() async throws {
        let world = try World()
        defer { world.remove() }

        let report = try await world.controller.setSlim(enabled: false, deviceID: world.deviceID)

        #expect(report.settings?.isSlimEnabled == false)
        #expect(await world.store.configuration().isSlimEnabled == true)
    }

    @Test("A change made through the controller signals the device's observers; a global one signals all")
    func changesSignalObservers() async throws {
        let world = try World()
        defer { world.remove() }
        var changes = world.controller.changes(for: world.deviceID).makeAsyncIterator()

        _ = try await world.controller.setSlim(enabled: false, deviceID: world.deviceID)
        #expect(await changes.next() != nil)

        // A global change reaches every device's observers.
        _ = try await world.controller.setSlim(enabled: true, deviceID: nil)
        #expect(await changes.next() != nil)
    }

    @Test("Turning a feature on reaches the device and comes back in the report")
    func enablingAFeatureReachesTheDevice() async throws {
        let world = try World()
        defer { world.remove() }

        let report = try await world.controller.setFeature(
            SimulatorFeatureID("photos-library"),
            enabled: true,
            reason: "action:add-media",
            deviceID: world.deviceID
        )

        #expect(await world.operations.changes() == [
            "photos-library:on:action:add-media",
        ])
        #expect(report.settings?.enabledFeatures == [SimulatorFeatureID("photos-library")])
    }

    @Test("Slimming now and putting it back reach the device")
    func liveOperationsReachTheDevice() async throws {
        let world = try World()
        defer { world.remove() }

        _ = try await world.controller.slimNow(deviceID: world.deviceID)
        _ = try await world.controller.restoreStock(deviceID: world.deviceID)

        #expect(await world.operations.changes() == ["slim-now", "restore-stock"])
    }

    @Test("Resetting a device forgets its choices without touching the guest")
    func resetIsConfigOnly() async throws {
        let world = try World()
        defer { world.remove() }
        _ = try await world.controller.setSlim(enabled: false, deviceID: world.deviceID)

        let report = try await world.controller.resetDevice(world.deviceID)

        // Back to the global default, which slims.
        #expect(report.settings?.isSlimEnabled == true)
        #expect(await world.operations.changes().isEmpty)
    }

    @Test("Every feature at once and taking back a home change reach the platform")
    func newChangesReachThePlatform() async throws {
        let world = try World()
        defer { world.remove() }

        let off = try await world.controller.setAll(enabled: false, reason: "user", deviceID: world.deviceID)
        _ = try await world.controller.requestHomeLayoutChange(.clearAppleWidgets, deviceID: world.deviceID)
        let cancelled = try await world.controller.cancelHomeLayoutChange(deviceID: world.deviceID)

        #expect(off.settings?.enabledFeatures.isEmpty == true)
        #expect(cancelled.homeLayout?.pending == nil)
        #expect(await world.operations.changes() == [
            "all:off:user", "home-layout:clear_apple_widgets", "home-layout:cancel",
        ])
    }

    @Test("Naming an app brings what its bundle declares")
    func reportCarriesTheApplication() async throws {
        let world = try World()
        defer { world.remove() }

        let report = try await world.controller.report(deviceID: world.deviceID, bundleID: "com.example.app")

        #expect(report.application?.bundleID == "com.example.app")
        #expect(report.application?.evidence.map(\.evidence) == ["aps-environment"])
    }

    @Test("A home screen change reaches the platform and comes back in the report")
    func homeLayoutChangeReachesThePlatform() async throws {
        let world = try World()
        defer { world.remove() }

        let report = try await world.controller.requestHomeLayoutChange(
            .clearAppleWidgets,
            deviceID: world.deviceID
        )

        #expect(await world.operations.changes() == ["home-layout:clear_apple_widgets"])
        #expect(report.homeLayout?.pending == .clearAppleWidgets)
        #expect(report.homeLayout?.appleWidgets == 7)
    }

    @Test("A host with no Simulator platform refuses instead of pretending")
    func withoutThePlatformEveryLiveOperationRefuses() async throws {
        let world = try World(withPlatform: false)
        defer { world.remove() }

        await #expect(throws: TrailError.self) { try await world.controller.catalog() }
        await #expect(throws: TrailError.self) {
            try await world.controller.slimNow(deviceID: world.deviceID)
        }
        await #expect(throws: TrailError.self) {
            try await world.controller.measure(deviceID: world.deviceID, topCount: 0)
        }
        // Config still answers: it is Trail's, not the platform's.
        #expect(await world.controller.report(deviceID: nil).config.isSlimEnabled == true)
    }

    @Test("An Android device says stock out loud rather than leaving the field empty")
    func androidIsExplicitlyStock() async throws {
        let world = try World()
        defer { world.remove() }
        let android = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "emulator-5554")

        let report = await world.controller.report(deviceID: android)

        #expect(report.state == .unmanaged)
        #expect(report.state?.condition == .stock)
    }

    private struct World {
        static let udid = "SIM-A"

        let directory: URL
        let store: DaemonSimulatorProfileStore
        let operations: FakeSimulatorProfileOperations
        let controller: DaemonSimulatorProfileController
        let deviceID: DeviceID

        init(withPlatform: Bool = true) throws {
            directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("trail-profile-controller-\(UUID().uuidString)", isDirectory: true)
            store = DaemonSimulatorProfileStore(dataDirectory: directory)
            // The platform writes the choice through the same store the daemon reads, exactly
            // as the iOS adapter does: it needs the before and the after to know which jobs to
            // move.
            operations = FakeSimulatorProfileOperations(store: store)
            controller = DaemonSimulatorProfileController(
                store: store,
                operations: withPlatform ? operations : nil
            )
            deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: Self.udid)
        }

        func remove() {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

/// A platform that records what it was asked to do, and always reports slim.
actor FakeSimulatorProfileOperations: SimulatorProfileOperating {
    private let store: any SimulatorProfileConfiguring
    private var recorded: [String] = []
    private var pendingLayout: SimulatorHomeLayoutChange?

    init(store: any SimulatorProfileConfiguring) {
        self.store = store
    }

    func changes() -> [String] { recorded }

    func simulatorProfileCatalog() async -> SimulatorProfileCatalogSummary? {
        SimulatorProfileCatalogSummary(
            version: 1,
            validatedRuntimeBuilds: ["24B114"],
            features: []
        )
    }

    func simulatorProfileState(_: DeviceID) async -> SimulatorProfileState? {
        SimulatorProfileState(condition: .slim, phase: .boot, catalogVersion: 1, runtimeBuild: "24B114")
    }

    func slimRunningSimulator(_: DeviceID) async throws -> SimulatorProfileState {
        recorded.append("slim-now")
        return SimulatorProfileState(condition: .slim, phase: .live)
    }

    func setSimulatorFeature(
        _ feature: SimulatorFeatureID,
        enabled: Bool,
        reason: String,
        on deviceID: DeviceID
    ) async throws -> SimulatorProfileState {
        recorded.append("\(feature.rawValue):\(enabled ? "on" : "off"):\(reason)")
        _ = try await store.setFeature(
            feature,
            enabled: enabled,
            reason: reason,
            forDevice: deviceID.nativeIdentifier
        )
        return SimulatorProfileState(condition: .slim, phase: .live)
    }

    func restoreSimulatorStock(_: DeviceID) async throws -> SimulatorProfileState {
        recorded.append("restore-stock")
        return SimulatorProfileState(condition: .stock)
    }

    func simulatorHomeLayout(_: DeviceID) async -> SimulatorHomeLayoutStatus? {
        SimulatorHomeLayoutStatus(appleWidgets: 7, pending: pendingLayout, canRestore: false)
    }

    func requestSimulatorHomeLayoutChange(
        _ change: SimulatorHomeLayoutChange,
        on _: DeviceID
    ) async throws -> SimulatorHomeLayoutStatus {
        recorded.append("home-layout:\(change.rawValue)")
        pendingLayout = change
        return SimulatorHomeLayoutStatus(appleWidgets: 7, pending: change, canRestore: false)
    }

    func cancelSimulatorHomeLayoutChange(on _: DeviceID) async throws -> SimulatorHomeLayoutStatus {
        recorded.append("home-layout:cancel")
        pendingLayout = nil
        return SimulatorHomeLayoutStatus(appleWidgets: 7, pending: nil, canRestore: false)
    }

    func setAllSimulatorFeatures(
        enabled: Bool,
        reason: String,
        on deviceID: DeviceID
    ) async throws -> SimulatorProfileState? {
        recorded.append("all:\(enabled ? "on" : "off"):\(reason)")
        _ = try await store.setDeviceFeatures(
            slim: true,
            enabled: enabled ? [SimulatorFeatureID("push")] : [],
            reason: reason,
            forDevice: deviceID.nativeIdentifier
        )
        return SimulatorProfileState(condition: .slim, phase: .live)
    }

    func simulatorAppFeatureEvidence(
        bundleID: String,
        on _: DeviceID
    ) async throws -> [SimulatorAppFeatureEvidence] {
        recorded.append("evidence:\(bundleID)")
        return [SimulatorAppFeatureEvidence(feature: SimulatorFeatureID("push"), evidence: "aps-environment")]
    }

    func measureSimulator(_: DeviceID, topCount _: Int) async -> SimulatorProfileMeasurement? {
        SimulatorProfileMeasurement(
            processCount: 112,
            physicalFootprintBytes: 3_221_225_472,
            hostLoadAverage1m: 4.2,
            hostSwapUsedBytes: 0
        )
    }
}
