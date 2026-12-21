import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct SimulatorSlimServiceTests {
    @Test("With slim off, Trail does not touch the Simulator at all")
    func offTouchesNothing() async throws {
        let world = try SlimWorld(config: SimulatorProfileConfig(isSlimEnabled: false))
        defer { world.remove() }

        #expect(await world.service.prepareSlimBoot(udid: world.udid, runtimeIdentifier: world.runtimeIdentifier) == nil)
        #expect(!world.store.exists)
        #expect(world.journal.entries() == [])
        #expect(await world.executor.arguments().isEmpty)
    }

    @Test("A slim boot writes the store and records what it will have to undo")
    func writesTheStoreAndJournalsIt() async throws {
        let world = try SlimWorld(config: SlimWorld.pushOn)
        defer { world.remove() }

        let plan = try #require(
            await world.service.prepareSlimBoot(
                udid: world.udid,
                runtimeIdentifier: world.runtimeIdentifier
            )
        )

        #expect(plan.resolution.desiredDisabledLabels == ["com.apple.newsd", "com.apple.triald"])
        #expect(try world.store.read() == ["com.apple.newsd": true, "com.apple.triald": true])
        #expect(world.journal.entry(udid: world.udid)?.mutation.disabledLabels
            == ["com.apple.newsd", "com.apple.triald"])
        // push is on here, so apsd keeps its job even though the runtime has it.
        #expect(!plan.resolution.desiredDisabledLabels.contains("com.apple.apsd"))
    }

    @Test("Writing the store is far quicker than the boot it precedes")
    func preparingIsCheap() async throws {
        let world = try SlimWorld(config: SlimWorld.pushOn)
        defer { world.remove() }

        let clock = ContinuousClock()
        let elapsed = try await clock.measure {
            _ = try #require(
                await world.service.prepareSlimBoot(
                    udid: world.udid,
                    runtimeIdentifier: world.runtimeIdentifier
                )
            )
        }

        #expect(elapsed < .milliseconds(200))
    }

    @Test("After the boot, the disabled bits are cleared and the journal is empty")
    func undoLeavesNothingBehind() async throws {
        let world = try SlimWorld(config: SlimWorld.pushOn)
        defer { world.remove() }
        let plan = try #require(
            await world.service.prepareSlimBoot(
                udid: world.udid,
                runtimeIdentifier: world.runtimeIdentifier
            )
        )
        await world.guest.setDisabled(["com.apple.newsd", "com.apple.triald"])

        let state = await world.service.completeSlimBoot(plan)
        await world.service.awaitUndo(udid: world.udid)

        #expect(state.condition == .slim)
        #expect(state.effectiveDisabled == ["com.apple.newsd", "com.apple.triald"])
        #expect(await world.guest.enabled() == ["com.apple.newsd", "com.apple.triald"])
        #expect(world.journal.entries() == [])
    }

    @Test("A feature changed after the undo is judged by what runs, not by the cleared store")
    func featureChangeAfterUndoIsJudgedLive() async throws {
        let world = try SlimWorld(config: SimulatorProfileConfig(isSlimEnabled: true))
        defer { world.remove() }
        let plan = try #require(
            await world.service.prepareSlimBoot(udid: world.udid, runtimeIdentifier: world.runtimeIdentifier)
        )
        await world.guest.setDisabled(["com.apple.apsd", "com.apple.newsd", "com.apple.triald"])
        _ = await world.service.completeSlimBoot(plan)
        await world.service.awaitUndo(udid: world.udid)
        // The undo's whole point: the guest's store has nothing of Trail's left in it.
        await world.guest.setDisabled([])
        await world.guest.setRunning([])

        let state = try await world.service.enableFeature(
            SimulatorFeatureID("push"),
            udid: world.udid,
            runtimeIdentifier: world.runtimeIdentifier,
            reason: "test"
        )

        #expect(state.condition == .slim)
        #expect(state.effectiveDisabled == ["com.apple.newsd", "com.apple.triald"])
        #expect(state.lost.isEmpty)
        #expect(state.phase == .boot)
    }

    @Test("A guest that went away mid-undo leaves the store clean instead")
    func undoFallsBackToTheStoreWhenTheGuestIsGone() async throws {
        let world = try SlimWorld(
            config: SlimWorld.pushOn,
            enableFails: true,
            powerState: .stopped
        )
        defer { world.remove() }
        let plan = try #require(
            await world.service.prepareSlimBoot(
                udid: world.udid,
                runtimeIdentifier: world.runtimeIdentifier
            )
        )
        await world.guest.setDisabled(["com.apple.newsd", "com.apple.triald"])

        await world.service.completeSlimBoot(plan)
        await world.service.awaitUndo(udid: world.udid)

        #expect(try world.store.read() == [:])
        #expect(world.journal.entries() == [])
    }

    @Test("A runtime build the catalog has not seen gets the slim boot")
    func unseenRuntimeBootsSlim() async throws {
        let world = try SlimWorld(config: SlimWorld.pushOn, runtimeBuild: "25A1")
        defer { world.remove() }

        let plan = try #require(
            await world.service.prepareSlimBoot(udid: world.udid, runtimeIdentifier: world.runtimeIdentifier)
        )

        #expect(plan.resolution.desiredDisabledLabels == ["com.apple.newsd", "com.apple.triald"])
        #expect(try world.store.read() == ["com.apple.newsd": true, "com.apple.triald": true])
    }

    @Test("A runtime build the catalog blocks boots stock")
    func blockedRuntimeBootsStock() async throws {
        let world = try SlimWorld(
            config: SlimWorld.pushOn,
            runtimeBuild: "25A1",
            blockedRuntimeBuilds: ["25A1"]
        )
        defer { world.remove() }

        #expect(await world.service.prepareSlimBoot(udid: world.udid, runtimeIdentifier: world.runtimeIdentifier) == nil)
        #expect(await world.service.state(udid: world.udid)?.condition == .unsupportedRuntime)
        #expect(!world.store.exists)
    }

    @Test("Overrides Trail did not write are reported and left alone")
    func foreignOverridesAreUntouched() async throws {
        let world = try SlimWorld(config: SlimWorld.pushOn)
        defer { world.remove() }
        try world.seedStore(["com.apple.sleepd": true])

        #expect(await world.service.prepareSlimBoot(udid: world.udid, runtimeIdentifier: world.runtimeIdentifier) == nil)
        #expect(await world.service.state(udid: world.udid)?.condition == .foreignOverrides)
        #expect(try world.store.read() == ["com.apple.sleepd": true])
        #expect(world.journal.entries() == [])
    }

    @Test("A Simulator that was already up is slimmed in place, writing nothing")
    func slimsARunningDeviceWithoutWriting() async throws {
        let world = try SlimWorld(config: SlimWorld.pushOn)
        defer { world.remove() }
        await world.guest.setRunning(["com.apple.newsd", "com.apple.triald", "com.apple.apsd"])

        let state = try #require(
            await world.service.slimRunningDevice(
                udid: world.udid,
                runtimeIdentifier: world.runtimeIdentifier
            )
        )

        #expect(state.condition == .slim)
        #expect(state.phase == .live)
        #expect(await world.guest.running() == ["com.apple.apsd"])
        #expect(!world.store.exists)
        #expect(world.journal.entries() == [])
    }

    @Test("A slim boot a dead daemon never undid is undone at the next start, in the guest")
    func recoversAgainstABootedGuest() async throws {
        let world = try SlimWorld(
            config: SlimWorld.pushOn,
            powerState: .started
        )
        defer { world.remove() }
        try world.journal.record(
            SlimJournalEntry(
                udid: world.udid,
                runtimeBuild: "24B114",
                mutation: try world.store.disable(["com.apple.newsd"])
            )
        )

        let recoveries = await world.service.recoverPendingSlimBoots()

        #expect(recoveries.map(\.outcome) == [.enabledInRunningGuest])
        #expect(await world.guest.enabled() == ["com.apple.newsd"])
        #expect(world.journal.entries() == [])
    }

    @Test("The same, with the device down: the store is what gets cleaned")
    func recoversAgainstAStoppedDevice() async throws {
        let world = try SlimWorld(
            config: SlimWorld.pushOn,
            powerState: .stopped
        )
        defer { world.remove() }
        try world.seedStore(["com.apple.companionappd": false])
        try world.journal.record(
            SlimJournalEntry(
                udid: world.udid,
                runtimeBuild: "24B114",
                mutation: try world.store.disable(["com.apple.newsd"])
            )
        )

        let recoveries = await world.service.recoverPendingSlimBoots()

        #expect(recoveries.map(\.outcome) == [.revertedInStore])
        // The runtime's own entry survives; only Trail's is taken back out.
        #expect(try world.store.read() == ["com.apple.companionappd": false])
        #expect(world.journal.entries() == [])
    }

    @Test("A recovery that fails keeps its entry for the next start")
    func failedRecoveryStaysJournaled() async throws {
        let world = try SlimWorld(
            config: SlimWorld.pushOn,
            enableFails: true,
            powerState: .started
        )
        defer { world.remove() }
        try world.journal.record(
            SlimJournalEntry(
                udid: world.udid,
                runtimeBuild: "24B114",
                mutation: try world.store.disable(["com.apple.newsd"])
            )
        )

        let recoveries = await world.service.recoverPendingSlimBoots()

        #expect(recoveries.map(\.outcome) == [.failed])
        #expect(world.journal.entries().count == 1)
    }

    @Test("The first service turned off on a stock device leaves every other listed one on")
    func firstDisableOnAStockDevice() async throws {
        let world = try SlimWorld(config: SimulatorProfileConfig(isSlimEnabled: false))
        defer { world.remove() }
        await world.guest.setRunning(["com.apple.apsd", "com.apple.newsd", "com.apple.triald"])

        _ = try await world.service.disableFeature(
            SimulatorFeatureID("wallpaper"),
            udid: world.udid,
            runtimeIdentifier: world.runtimeIdentifier,
            reason: "user"
        )

        let settings = await world.profileConfiguration.settings(forDevice: world.udid)
        #expect(settings.isSlimEnabled)
        #expect(settings.enabledFeatures.contains(SimulatorFeatureID("push")))
        #expect(!settings.enabledFeatures.contains(SimulatorFeatureID("wallpaper")))
        // push stays; the hidden ones go with the first choice, as they always do when slim.
        #expect(await world.guest.running() == ["com.apple.apsd"])
    }

    @Test("Every service off, then every one on: the guest follows, and hidden ones stay off")
    func allOffThenAllOn() async throws {
        let world = try SlimWorld(config: SlimWorld.pushOn)
        defer { world.remove() }
        await world.guest.setRunning(["com.apple.apsd"])

        _ = try await world.service.setAllFeatures(
            enabled: false,
            udid: world.udid,
            runtimeIdentifier: world.runtimeIdentifier,
            reason: "user"
        )
        #expect(await world.guest.running() == [])

        _ = try await world.service.setAllFeatures(
            enabled: true,
            udid: world.udid,
            runtimeIdentifier: world.runtimeIdentifier,
            reason: "user"
        )
        let bootstrapped = await world.executor.arguments().filter { $0.contains("bootstrap") }.flatMap { $0 }
        #expect(bootstrapped.contains { $0.hasSuffix("com.apple.apsd.plist") })
        #expect(!bootstrapped.contains { $0.hasSuffix("com.apple.triald.plist") })
        let settings = await world.profileConfiguration.settings(forDevice: world.udid)
        #expect(settings.enabledFeatures.contains(SimulatorFeatureID("wallpaper")))
        #expect(!settings.enabledFeatures.contains(SimulatorFeatureID("telemetry-diagnostics")))
    }

    @Test("A device that is down only keeps the choice, for its next boot")
    func aDownDeviceOnlyKeepsTheChoice() async throws {
        let world = try SlimWorld(config: SlimWorld.pushOn, powerState: .stopped)
        defer { world.remove() }

        _ = try await world.service.setAllFeatures(
            enabled: false,
            udid: world.udid,
            runtimeIdentifier: world.runtimeIdentifier,
            reason: "user"
        )

        #expect(await world.executor.arguments().allSatisfy { !$0.contains("spawn") })
        let settings = await world.profileConfiguration.settings(forDevice: world.udid)
        // push was on globally; this device's own "all off" wins over it.
        #expect(settings.enabledFeatures.subtracting(settings.disabledFeatures).isEmpty)
    }

    @Test("A hidden service is never turned on, even when asked")
    func hiddenServicesRefuseToTurnOn() async throws {
        let world = try SlimWorld(config: SlimWorld.pushOn)
        defer { world.remove() }

        await #expect(throws: TrailError.self) {
            try await world.service.enableFeature(
                SimulatorFeatureID("telemetry-diagnostics"),
                udid: world.udid,
                runtimeIdentifier: world.runtimeIdentifier,
                reason: "agent"
            )
        }
    }

    @Test("The wallpaper gallery goes with the wallpaper: turning it on keeps the gallery")
    func wallpaperGalleryFollowsWallpaper() async throws {
        let world = try SlimWorld(config: SlimWorld.pushOn, powerState: .stopped)
        defer { world.remove() }
        #expect(!(await world.profileConfiguration.settings(forDevice: world.udid).keepsWallpaperGallery))

        _ = try await world.service.enableFeature(
            SimulatorProfileSettings.wallpaperFeature,
            udid: world.udid,
            runtimeIdentifier: world.runtimeIdentifier,
            reason: "user"
        )

        #expect(await world.profileConfiguration.settings(forDevice: world.udid).keepsWallpaperGallery)
    }

    @Test("An empty journal costs nothing at start")
    func recoveryOnACleanJournalIsFree() async throws {
        let world = try SlimWorld(config: SlimWorld.pushOn)
        defer { world.remove() }

        #expect(await world.service.recoverPendingSlimBoots() == [])
        #expect(await world.executor.arguments().isEmpty)
    }

    @Test("The environment can turn slimming off; nothing or a typo keeps the default, on")
    func environmentSeedsTheConfig() {
        #expect(SimulatorSlimEnvironment.seedConfig([:]).isSlimEnabled)
        #expect(!SimulatorSlimEnvironment.seedConfig(["TRAIL_SIMULATOR_SLIM": "off"]).isSlimEnabled)
        #expect(SimulatorSlimEnvironment.seedConfig(["TRAIL_SIMULATOR_SLIM": "on"])
            == SimulatorProfileConfig(isSlimEnabled: true))
        // The words from when profiles had presets still mean on.
        #expect(SimulatorSlimEnvironment.seedConfig(["TRAIL_SIMULATOR_SLIM": "lean"])
            == SimulatorProfileConfig(isSlimEnabled: true))
        #expect(SimulatorSlimEnvironment.seedConfig(["TRAIL_SIMULATOR_SLIM": "minimal"])
            == SimulatorProfileConfig(isSlimEnabled: true))
        #expect(SimulatorSlimEnvironment.seedConfig(["TRAIL_SIMULATOR_SLIM": "leen"]).isSlimEnabled)
        #expect(!SimulatorSlimEnvironment.seedConfig(["TRAIL_SIMULATOR_SLIM": "stock"]).isSlimEnabled)
    }
}

/// A Simulator world on disk and in memory: a runtime root with three known jobs, a private
/// override-store root, a journal directory, and a guest that answers launchctl.
private struct SlimWorld {
    static let knownLabels = ["com.apple.apsd", "com.apple.newsd", "com.apple.triald"]
    /// Slim, with push the one feature on: apsd stays, the hidden newsd and triald go.
    static let pushOn = SimulatorProfileConfig(isSlimEnabled: true, enabledFeatures: [SimulatorFeatureID("push")])

    let udid = "SIM-SLIM"
    let runtimeIdentifier = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
    let root: URL
    let store: SimulatorOverrideStore
    let journal: SlimJournal
    let guest: LaunchctlWorld
    let executor: LaunchctlWorld
    let profileConfiguration: InMemoryProfileConfiguration
    let service: SimulatorSlimService

    init(
        config: SimulatorProfileConfig,
        runtimeBuild: String = "24B114",
        blockedRuntimeBuilds: Set<String> = [],
        enableFails: Bool = false,
        powerState: DeviceObservedState = .started
    ) throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("trail-slim-world-\(UUID().uuidString)", isDirectory: true)
        let runtimeRoot = root.appendingPathComponent("RuntimeRoot", isDirectory: true)
        let daemons = runtimeRoot
            .appendingPathComponent("System", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchDaemons", isDirectory: true)
        try FileManager.default.createDirectory(at: daemons, withIntermediateDirectories: true)
        for label in Self.knownLabels {
            let data = try PropertyListSerialization.data(
                fromPropertyList: ["Label": label],
                format: .xml,
                options: 0
            )
            try data.write(to: daemons.appendingPathComponent("\(label).plist"))
        }

        let storeRoot = root.appendingPathComponent("var-tmp", isDirectory: true)
        let dataDirectory = root.appendingPathComponent("data", isDirectory: true)
        guest = LaunchctlWorld(
            runtimeIdentifier: runtimeIdentifier,
            runtimeBuild: runtimeBuild,
            runtimeRoot: runtimeRoot,
            enableFails: enableFails
        )
        executor = guest
        store = SimulatorOverrideStore(udid: udid, rootDirectory: storeRoot)
        journal = SlimJournal(directory: dataDirectory)
        profileConfiguration = InMemoryProfileConfiguration(config)
        service = SimulatorSlimService(
            configuration: profileConfiguration,
            dataDirectory: dataDirectory,
            commandExecutor: guest,
            powerStateReader: StubPowerStateReader(state: powerState),
            overrideStoreRoot: storeRoot,
            catalogLoader: {
                let shipped = try SimulatorFeatureCatalog.bundled()
                return SimulatorFeatureCatalog(
                    version: shipped.version,
                    blockedRuntimeBuilds: blockedRuntimeBuilds,
                    features: shipped.features,
                    forbiddenLabels: shipped.forbiddenLabels,
                    forbiddenLabelPrefixes: shipped.forbiddenLabelPrefixes,
                    outOfCatalogLabels: shipped.outOfCatalogLabels,
                    outOfCatalogLabelPrefixes: shipped.outOfCatalogLabelPrefixes
                )
            }
        )
    }

    func seedStore(_ entries: [String: Bool]) throws {
        try FileManager.default.createDirectory(
            at: store.directoryURL,
            withIntermediateDirectories: true
        )
        let data = try PropertyListSerialization.data(fromPropertyList: entries, format: .xml, options: 0)
        try data.write(to: store.fileURL)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

/// Answers `simctl list runtimes` and the launchctl verbs, remembering what was asked.
private actor LaunchctlWorld: SimulatorCommandExecuting {
    private let runtimeIdentifier: String
    private let runtimeBuild: String
    private let runtimeRoot: URL
    private let enableFails: Bool
    private var disabledLabels: Set<String> = []
    private var runningLabels: Set<String> = []
    private var enabledLabels: Set<String> = []
    private var observedArguments: [[String]] = []

    init(runtimeIdentifier: String, runtimeBuild: String, runtimeRoot: URL, enableFails: Bool) {
        self.runtimeIdentifier = runtimeIdentifier
        self.runtimeBuild = runtimeBuild
        self.runtimeRoot = runtimeRoot
        self.enableFails = enableFails
    }

    func setDisabled(_ labels: Set<String>) { disabledLabels = labels }

    func setRunning(_ labels: Set<String>) { runningLabels = labels }

    func enabled() -> [String] { enabledLabels.sorted() }

    func running() -> [String] { runningLabels.sorted() }

    func arguments() -> [[String]] { observedArguments }

    func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> SimulatorCommandResult {
        observedArguments.append(command.arguments)
        let arguments = command.arguments

        if arguments.contains("runtimes") {
            let json = """
            {"runtimes": [{"identifier": "\(runtimeIdentifier)", "buildversion": "\(runtimeBuild)",
             "version": "27.2", "isAvailable": true, "runtimeRoot": "\(runtimeRoot.path)"}]}
            """
            return succeeded(json)
        }
        if arguments.contains("print-disabled") {
            let body = disabledLabels.sorted().map { "\t\"\($0)\" => disabled" }.joined(separator: "\n")
            return succeeded("system/ = {\n\(body)\n}")
        }
        if arguments.last == "list" {
            var pid = 100
            var lines = ["PID\tStatus\tLabel"]
            for label in runningLabels.sorted() {
                pid += 1
                lines.append("\(pid)\t0\t\(label)")
            }
            return succeeded(lines.joined(separator: "\n"))
        }
        if arguments.contains("enable") {
            guard !enableFails else { return failed("Could not enable the service.") }
            if let target = arguments.last?.split(separator: "/").last {
                enabledLabels.insert(String(target))
                disabledLabels.remove(String(target))
            }
            return succeeded("")
        }
        if arguments.contains("bootout") {
            if let target = arguments.last?.split(separator: "/").last {
                runningLabels.remove(String(target))
            }
            return succeeded("")
        }
        return succeeded("")
    }

    private func succeeded(_ output: String) -> SimulatorCommandResult {
        SimulatorCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
    }

    private func failed(_ reason: String) -> SimulatorCommandResult {
        SimulatorCommandResult(termination: .exited(1), standardOutput: "", standardError: reason)
    }

    nonisolated func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        preconditionFailure("The slim service uses only finite Simulator commands.")
    }
}

private struct StubPowerStateReader: SimulatorPowerStateReading {
    let state: DeviceObservedState

    func observedState(udid _: String) async -> DeviceObservedState? { state }
}


/// A profile config that lives only in memory, so a service test is about the service.
actor InMemoryProfileConfiguration: SimulatorProfileConfiguring {
    private var config: SimulatorProfileConfig

    init(_ config: SimulatorProfileConfig) {
        self.config = config
    }

    func configuration() async -> SimulatorProfileConfig { config }

    func settings(forDevice udid: String) async -> SimulatorProfileSettings {
        config.settings(forDevice: udid)
    }

    func notices(forDevice udid: String) async -> [SimulatorFeatureNotice] {
        config.devices[udid]?.notices ?? []
    }

    @discardableResult
    func setFeature(
        _ feature: SimulatorFeatureID,
        enabled: Bool,
        reason: String,
        forDevice udid: String
    ) async throws -> SimulatorProfileSettings {
        var device = config.devices[udid] ?? SimulatorProfileDeviceConfig()
        if enabled {
            device.enabledFeatures.insert(feature)
            device.disabledFeatures.remove(feature)
            device.enablementReasons.removeAll { $0.feature == feature }
            device.enablementReasons.append(
                SimulatorFeatureEnablement(feature: feature, reason: reason)
            )
            device.notices.removeAll { $0.feature == feature }
        } else {
            device.enabledFeatures.remove(feature)
            device.disabledFeatures.insert(feature)
            device.enablementReasons.removeAll { $0.feature == feature }
        }
        config.devices[udid] = device
        return config.settings(forDevice: udid)
    }

    @discardableResult
    func setSlim(enabled: Bool, forDevice udid: String?) async throws -> SimulatorProfileConfig {
        if let udid {
            var device = config.devices[udid] ?? SimulatorProfileDeviceConfig()
            device.isSlimEnabled = enabled
            config.devices[udid] = device
        } else {
            config.isSlimEnabled = enabled
        }
        return config
    }

    @discardableResult
    func setDeviceFeatures(
        slim: Bool,
        enabled: Set<SimulatorFeatureID>,
        reason: String,
        forDevice udid: String
    ) async throws -> SimulatorProfileSettings {
        var device = config.devices[udid] ?? SimulatorProfileDeviceConfig()
        device.isSlimEnabled = slim
        device.enabledFeatures = enabled
        device.disabledFeatures = config.enabledFeatures.subtracting(enabled)
        device.enablementReasons = enabled.sorted().map {
            SimulatorFeatureEnablement(feature: $0, reason: reason)
        }
        config.devices[udid] = device
        return config.settings(forDevice: udid)
    }

    @discardableResult
    func resetDevice(_ udid: String) async throws -> SimulatorProfileSettings {
        config.devices.removeValue(forKey: udid)
        return config.settings(forDevice: udid)
    }

    func raiseNotice(_ notice: SimulatorFeatureNotice, forDevice udid: String) async throws {
        var device = config.devices[udid] ?? SimulatorProfileDeviceConfig()
        guard !device.notices.contains(where: { $0.feature == notice.feature }) else { return }
        device.notices.append(notice)
        config.devices[udid] = device
    }

    func clearNotice(feature: SimulatorFeatureID, forDevice udid: String) async throws {
        guard var device = config.devices[udid] else { return }
        device.notices.removeAll { $0.feature == feature }
        config.devices[udid] = device
    }
}
