import Dispatch
import Foundation
import TrailRuntime

/// Reads the environment switch that seeds a Trail with no profile config yet.
///
/// `TRAIL_SIMULATOR_SLIM=off|on` (`stock`, `lean` and `minimal` are still read: the first is off,
/// the others on). Anything else is off, with a debug line: a typo
/// must never silently slim someone's Simulator. Once the config document exists, it is the only
/// source of truth and this is not consulted again.
public enum SimulatorSlimEnvironment {
    public static func seedConfig(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> SimulatorProfileConfig {
        guard let raw = environment["TRAIL_SIMULATOR_SLIM"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !raw.isEmpty
        else {
            return .default
        }
        switch raw {
        case "off", "stock", "0", "false":
            return SimulatorProfileConfig(isSlimEnabled: false)
        case "on", "1", "true", "lean", "minimal":
            return SimulatorProfileConfig(isSlimEnabled: true)
        default:
            IOSSimulatorLog.runtime.debug(
                "TRAIL_SIMULATOR_SLIM=\(raw, privacy: .private) is not a profile; keeping the default (slim on)."
            )
            return .default
        }
    }
}

extension SimulatorProfileSettings {
    var request: SimulatorProfileRequest {
        SimulatorProfileRequest(
            enabledFeatures: enabledFeatures,
            disabledFeatures: disabledFeatures,
            keepLabels: keepLabels
        )
    }
}

/// What a slim boot is about to do, carried from before `simctl boot` to after `bootstatus`.
public struct SimulatorSlimBootPlan: Sendable {
    public let udid: String
    public let runtimeBuild: String
    public let mutation: SimulatorOverrideMutation
    public let resolution: SimulatorProfileResolution
    let inventory: RuntimeLaunchdInventory
}

/// Reads a Simulator's power state. The adapter hands in CoreSimulator's; tests hand in theirs.
protocol SimulatorPowerStateReading: Sendable {
    func observedState(udid: String) async -> DeviceObservedState?
}

/// Runs the slim boot and its undo, and keeps what each device's profile actually is.
///
/// The shape is fixed by how `launchd_sim` works: it reads the override store once, when it
/// starts, and writes the store back from memory when it stops. So Trail writes the store while
/// the device is down, boots, and then clears the disabled bits from the running guest. The jobs
/// stay unloaded for this session — they are already not running — and the store the guest writes
/// at shutdown has nothing of Trail's in it. Outside Trail, in Xcode or at the next boot, the
/// Simulator is an ordinary one.
///
/// A device that is already running takes the other path: its jobs are unloaded directly and
/// nothing is written at all.
public actor SimulatorSlimService {
    private let configuration: any SimulatorProfileConfiguring
    private let catalog: SimulatorFeatureCatalog?
    private let catalogFailure: (any Error)?
    private let journal: SlimJournal
    private let commandExecutor: any SimulatorCommandExecuting
    private let xcrunPath: String
    private let powerStateReader: any SimulatorPowerStateReading
    private let inventories = RuntimeLaunchdInventoryCache()
    private let overrideStoreRoot: URL
    private let commandTimeoutNanoseconds: UInt64
    private let posterReaper: PosterGalleryReaper
    private let reapDelays: [Duration]
    private let homeLayouts: SimulatorHomeLayoutStore
    private let widgetMeter: AppleWidgetMeter

    private var runtimesByIdentifier: [String: SimulatorRuntimeDescriptor]?
    private var states: [String: SimulatorProfileState] = [:]
    private var undoTasks: [String: Task<Void, Never>] = [:]
    private var reapTasks: [String: Task<Void, Never>] = [:]
    /// The boot of each device already slimmed when a Session opened on it, so a Session reopening
    /// on the same boot (reconnect, a second client) does not slim it again.
    private var slimmedOnSessionOpen: [String: String] = [:]

    init(
        configuration: any SimulatorProfileConfiguring,
        dataDirectory: URL,
        commandExecutor: any SimulatorCommandExecuting,
        powerStateReader: any SimulatorPowerStateReading,
        xcrunPath: String = "/usr/bin/xcrun",
        overrideStoreRoot: URL = URL(fileURLWithPath: "/private/var/tmp", isDirectory: true),
        commandTimeoutNanoseconds: UInt64 = 30_000_000_000,
        posterReaper: PosterGalleryReaper = PosterGalleryReaper(),
        // The gallery fills in while the guest settles, so one pass right after boot finds little.
        reapDelays: [Duration] = [.seconds(20), .seconds(60), .seconds(120)],
        deviceDataDirectory: @escaping @Sendable (String) -> URL = PosterGalleryReaper.coreSimulatorDataDirectory,
        widgetMeter: AppleWidgetMeter = AppleWidgetMeter(),
        catalogLoader: () throws -> SimulatorFeatureCatalog = { try SimulatorFeatureCatalog.bundled() }
    ) {
        self.widgetMeter = widgetMeter
        self.configuration = configuration
        self.commandExecutor = commandExecutor
        self.powerStateReader = powerStateReader
        self.xcrunPath = xcrunPath
        self.overrideStoreRoot = overrideStoreRoot
        self.commandTimeoutNanoseconds = commandTimeoutNanoseconds
        self.posterReaper = posterReaper
        self.reapDelays = reapDelays
        homeLayouts = SimulatorHomeLayoutStore(
            dataDirectory: dataDirectory,
            deviceDataDirectory: deviceDataDirectory
        )
        journal = SlimJournal(directory: dataDirectory)
        // A build without its catalog resource degrades to stock with a diagnostic; it
        // never fails a boot.
        do {
            catalog = try catalogLoader()
            catalogFailure = nil
        } catch {
            catalog = nil
            catalogFailure = error
            IOSSimulatorLog.runtime.debug(
                "The Simulator feature catalog is unavailable; every device stays stock. cause=\(error: error)"
            )
        }
    }

    public var hasCatalog: Bool { catalog != nil }

    public func state(udid: String) -> SimulatorProfileState? { states[udid] }

    /// Host pids of the running jobs this device's profile keeps off. Empty without a profile
    /// (nothing to watch, no crossing into the guest) or when the guest cannot be read.
    public func profileProcessIDs(udid: String) async -> Set<Int32> {
        guard let desired = states[udid]?.desiredDisabled, !desired.isEmpty else { return [] }
        do {
            return try await control(udid: udid).runningProcessIDs(of: Set(desired))
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Could not list the profile's job processes of \(udid, privacy: .id); watching none. cause=\(error: error)"
            )
            return []
        }
    }

    // MARK: - Slim at boot

    /// Writes the override store of a shut-down device, after recording what it will have to undo.
    ///
    /// `nil` means the device boots stock — the switch is off, the catalog blocks the runtime
    /// build, or someone else's overrides are already in the store.
    public func prepareSlimBoot(
        udid: String,
        runtimeIdentifier: String
    ) async -> SimulatorSlimBootPlan? {
        guard let catalog else { return nil }
        let settings = await configuration.settings(forDevice: udid)
        guard settings.isSlimEnabled else { return nil }
        guard let runtime = await runtime(for: runtimeIdentifier) else {
            record(udid: udid, state: SimulatorProfileState(condition: .stock))
            return nil
        }
        guard catalog.supportsRuntimeBuild(runtime.build) else {
            IOSSimulatorLog.runtime.notice(
                "Simulator runtime \(runtime.build, privacy: .private) is blocked by the catalog; booting \(udid, privacy: .id) stock."
            )
            record(
                udid: udid,
                state: SimulatorProfileState(
                    condition: .unsupportedRuntime,
                    catalogVersion: catalog.version,
                    runtimeBuild: runtime.build
                )
            )
            return nil
        }

        let inventory: RuntimeLaunchdInventory
        let mutation: SimulatorOverrideMutation
        let resolution: SimulatorProfileResolution
        let store = SimulatorOverrideStore(udid: udid, rootDirectory: overrideStoreRoot)
        do {
            inventory = try inventories.inventory(
                runtimeBuild: runtime.build,
                runtimeRoot: runtime.rootURL
            )
            resolution = catalog.resolve(settings.request, availableLabels: inventory.labels)
            guard !resolution.desiredDisabledLabels.isEmpty else { return nil }

            // Overrides Trail did not write — someone ran simslim by hand, or another tool did.
            // Trail reports them and leaves the device alone.
            let existing = try store.read().filter { $0.value }.keys
            let ours = Set(journal.entry(udid: udid)?.mutation.disabledLabels ?? [])
            let foreign = Set(existing).subtracting(ours)
            guard foreign.isEmpty else {
                IOSSimulatorLog.runtime.notice(
                    "Simulator \(udid, privacy: .id) already has \(foreign.count, privacy: .public) override(s) Trail did not write; leaving it alone."
                )
                record(
                    udid: udid,
                    state: SimulatorProfileState(
                        condition: .foreignOverrides,
                        catalogVersion: catalog.version,
                        runtimeBuild: runtime.build
                    )
                )
                return nil
            }

            mutation = try store.plan(disabling: resolution.desiredDisabledLabels)
            try journal.record(
                SlimJournalEntry(udid: udid, runtimeBuild: runtime.build, mutation: mutation)
            )
            try store.apply(mutation)
        } catch {
            IOSSimulatorLog.runtime.notice(
                "Could not prepare a slim boot for \(udid, privacy: .id); booting stock. cause=\(error: error)"
            )
            try? journal.clear(udid: udid)
            record(udid: udid, state: SimulatorProfileState(condition: .stock))
            return nil
        }

        return SimulatorSlimBootPlan(
            udid: udid,
            runtimeBuild: runtime.build,
            mutation: mutation,
            resolution: resolution,
            inventory: inventory
        )
    }

    /// Proves the boot against the guest, then starts putting the store back in the background.
    ///
    /// The undo does not block the caller: readiness is already established, and the jobs it
    /// re-enables stay unloaded until something asks for them.
    @discardableResult
    public func completeSlimBoot(_ plan: SimulatorSlimBootPlan) async -> SimulatorProfileState {
        let control = control(udid: plan.udid)
        let state = await SimulatorProfileReconciler(control: control).reconcile(
            desiredDisabled: Set(plan.resolution.desiredDisabledLabels),
            phase: .boot,
            missingInRuntime: plan.resolution.missingInRuntime,
            catalogVersion: catalog?.version ?? 0,
            runtimeBuild: plan.runtimeBuild
        )
        let enriched = await enrich(state, udid: plan.udid)
        record(udid: plan.udid, state: enriched)
        startUndo(plan: plan, state: enriched)
        startReapingPosterGallery(udid: plan.udid)
        return enriched
    }

    private func startUndo(plan: SimulatorSlimBootPlan, state: SimulatorProfileState) {
        undoTasks[plan.udid]?.cancel()
        undoTasks[plan.udid] = Task { [weak self] in
            guard let self else { return }
            await self.undo(plan: plan, observed: state)
        }
    }

    /// Terminates the wallpaper extensions that run only for the picker's gallery, a few times
    /// while the guest settles. Nothing is written; see `PosterGalleryReaper`.
    private func startReapingPosterGallery(udid: String) {
        reapTasks[udid]?.cancel()
        let reaper = posterReaper
        let delays = reapDelays
        let configuration = configuration
        reapTasks[udid] = Task {
            let settings = await configuration.settings(forDevice: udid)
            guard settings.isSlimEnabled, !settings.keepsWallpaperGallery else { return }
            var total: [String] = []
            for delay in delays {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    IOSSimulatorLog.runtime.debug(
                        "Stopped reaping the wallpaper gallery of \(udid, privacy: .id): \(error: error)"
                    )
                    return
                }
                total += reaper.reap(udid: udid)
            }
            if !total.isEmpty {
                IOSSimulatorLog.runtime.notice(
                    "Terminated \(total.count, privacy: .public) wallpaper extension(s) of \(udid, privacy: .id) that only fill the gallery: \(Set(total).sorted().joined(separator: ", "), privacy: .private)"
                )
            }
        }
    }

    /// Blocks until a device's undo has finished. For tests and for an orderly shutdown.
    public func awaitUndo(udid: String) async {
        await undoTasks[udid]?.value
    }

    private func undo(plan: SimulatorSlimBootPlan, observed: SimulatorProfileState) async {
        record(
            udid: plan.udid,
            state: SimulatorProfileState(
                condition: .undoing,
                phase: .boot,
                desiredDisabled: observed.desiredDisabled,
                effectiveDisabled: observed.effectiveDisabled,
                lost: observed.lost,
                runningButDisabled: observed.runningButDisabled,
                missingInRuntime: observed.missingInRuntime,
                catalogVersion: observed.catalogVersion,
                runtimeBuild: observed.runtimeBuild
            )
        )

        let started = DispatchTime.now().uptimeNanoseconds
        let outcome = await control(udid: plan.udid).enable(labels: plan.mutation.disabledLabels)
        IOSSimulatorLog.runtime.debug(
            "Undid the slim boot of \(plan.udid, privacy: .id): enabled=\(outcome.succeeded.count, privacy: .public) failed=\(outcome.failures.count, privacy: .public) elapsedMs=\(outcome.elapsedNanoseconds / 1_000_000, privacy: .public)"
        )

        if !outcome.isComplete {
            // The guest may have gone away mid-undo. With the device down, the store is the only
            // thing left to clean, and it is the one that would outlive Trail.
            let powerState = await powerStateReader.observedState(udid: plan.udid)
            if powerState != .started {
                let store = SimulatorOverrideStore(udid: plan.udid, rootDirectory: overrideStoreRoot)
                do {
                    _ = try store.revert(plan.mutation)
                } catch {
                    IOSSimulatorLog.runtime.notice(
                        "Could not put the override store of \(plan.udid, privacy: .id) back; the journal keeps it for the next start. cause=\(error: error)"
                    )
                    record(udid: plan.udid, state: observed)
                    return
                }
            } else {
                IOSSimulatorLog.runtime.notice(
                    "\(outcome.failures.count, privacy: .public) job(s) of \(plan.udid, privacy: .id) could not be re-enabled; the journal keeps them for the next start."
                )
                record(udid: plan.udid, state: observed)
                return
            }
        }

        try? journal.clear(udid: plan.udid)
        record(udid: plan.udid, state: observed)
        IOSSimulatorLog.runtime.debug(
            "Slim boot of \(plan.udid, privacy: .id) leaves nothing written; totalMs=\((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000, privacy: .public)"
        )
    }

    // MARK: - The home screen layout, only because the person asked

    public func homeLayoutStatus(udid: String) -> SimulatorHomeLayoutStatus {
        homeLayouts.status(udid: udid)
    }

    public func requestHomeLayoutChange(
        _ change: SimulatorHomeLayoutChange,
        udid: String
    ) throws -> SimulatorHomeLayoutStatus {
        try homeLayouts.request(change, udid: udid)
    }

    public func cancelHomeLayoutChange(udid: String) throws -> SimulatorHomeLayoutStatus {
        try homeLayouts.cancelPending(udid: udid)
    }

    /// The layout status, with what Apple's widgets hold now when the device runs.
    public func homeLayoutStatusMeasured(udid: String) -> SimulatorHomeLayoutStatus {
        let status = homeLayouts.status(udid: udid)
        return SimulatorHomeLayoutStatus(
            appleWidgets: status.appleWidgets,
            pending: status.pending,
            canRestore: status.canRestore,
            appleWidgetsFootprintBytes: widgetMeter.appleWidgetsFootprint(udid: udid)
        )
    }

    /// Applies a layout change the person asked for. The device must be down: this runs in the
    /// boot path, before `simctl boot`, whether or not the Simulator boots slim.
    @discardableResult
    public func applyPendingHomeLayoutChange(udid: String) -> SimulatorHomeLayoutChange? {
        homeLayouts.applyPending(udid: udid)
    }

    // MARK: - Slim a device that is already running

    /// Unloads the profile's jobs in a guest that is already up, writing nothing at all.
    @discardableResult
    public func slimRunningDevice(
        udid: String,
        runtimeIdentifier: String
    ) async -> SimulatorProfileState? {
        guard let catalog else { return nil }
        let settings = await configuration.settings(forDevice: udid)
        guard settings.isSlimEnabled else { return nil }
        guard let runtime = await runtime(for: runtimeIdentifier),
              catalog.supportsRuntimeBuild(runtime.build)
        else {
            return nil
        }
        guard let inventory = try? inventories.inventory(
            runtimeBuild: runtime.build,
            runtimeRoot: runtime.rootURL
        ) else {
            return nil
        }
        let resolution = catalog.resolve(settings.request, availableLabels: inventory.labels)
        guard !resolution.desiredDisabledLabels.isEmpty else { return nil }

        let control = control(udid: udid)
        // Only jobs still loaded cost a crossing: after Trail's own slim boot, or a second slim,
        // most are already gone and each `bootout` would take ~0.1 s to say so.
        let toUnload: [String]
        do {
            let loaded = try await control.loadedLabels()
            toUnload = resolution.desiredDisabledLabels.filter { loaded.contains($0) }
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Could not read the loaded jobs of \(udid, privacy: .id) before slimming; unloading every desired label. cause=\(error: error)"
            )
            toUnload = resolution.desiredDisabledLabels
        }
        // Nothing left to unload (Trail booted it slim): its state stays the slim boot's.
        if toUnload.isEmpty, let existing = states[udid] { return existing }
        let outcome = await control.bootout(labels: toUnload)
        IOSSimulatorLog.runtime.debug(
            "Slimmed the running Simulator \(udid, privacy: .id): unloaded=\(outcome.succeeded.count, privacy: .public) already-gone=\(outcome.failures.count, privacy: .public) elapsedMs=\(outcome.elapsedNanoseconds / 1_000_000, privacy: .public)"
        )

        let state = await SimulatorProfileReconciler(control: control).reconcile(
            desiredDisabled: Set(resolution.desiredDisabledLabels),
            phase: .live,
            missingInRuntime: resolution.missingInRuntime,
            catalogVersion: catalog.version,
            runtimeBuild: runtime.build
        )
        let enriched = await enrich(state, udid: udid)
        record(udid: udid, state: enriched)
        startReapingPosterGallery(udid: udid)
        return enriched
    }

    /// Slims a running Simulator when a Session opens on it: the person picked a
    /// device that was booted outside Trail, or booted by Trail with services on and turned off
    /// since. Once per boot; a Session reopening on the same boot leaves it alone.
    public func slimOnSessionOpen(udid: String, runtimeIdentifier: String, bootIdentity: String) async {
        guard slimmedOnSessionOpen[udid] != bootIdentity else { return }
        slimmedOnSessionOpen[udid] = bootIdentity
        await slimRunningDevice(udid: udid, runtimeIdentifier: runtimeIdentifier)
    }

    // MARK: - Turning a feature on or off, because the person asked

    /// Loads a feature's jobs into a running guest and remembers the choice for this device.
    ///
    /// Trail only ever gets here because someone said yes: a notice offers, this applies.
    /// One crossing to bootstrap the jobs, plus one per label only when the slim boot's undo has
    /// not yet cleared their disabled bit.
    @discardableResult
    public func enableFeature(
        _ feature: SimulatorFeatureID,
        udid: String,
        runtimeIdentifier: String,
        reason: String
    ) async throws -> SimulatorProfileState {
        try await changeFeature(feature, enabled: true, udid: udid, runtimeIdentifier: runtimeIdentifier, reason: reason)
    }

    /// Unloads a feature's jobs from a running guest and remembers the choice for this device.
    @discardableResult
    public func disableFeature(
        _ feature: SimulatorFeatureID,
        udid: String,
        runtimeIdentifier: String,
        reason: String
    ) async throws -> SimulatorProfileState {
        try await changeFeature(feature, enabled: false, udid: udid, runtimeIdentifier: runtimeIdentifier, reason: reason)
    }

    func changeFeature(
        _ feature: SimulatorFeatureID,
        enabled: Bool,
        udid: String,
        runtimeIdentifier: String,
        reason: String
    ) async throws -> SimulatorProfileState {
        guard let catalog, catalog.feature(feature) != nil else {
            throw TrailError(
                code: .invalidArgument,
                message: "This Simulator feature is not in Trail's catalog.",
                details: [.init(key: "feature", value: feature.rawValue)]
            )
        }
        let (runtime, inventory) = try await runtimeAndInventory(runtimeIdentifier)

        if enabled, catalog.feature(feature)?.hidden == true {
            throw TrailError(
                code: .invalidArgument,
                message: "This Simulator feature is never turned on: nothing an app can reach needs it.",
                details: [.init(key: "feature", value: feature.rawValue)]
            )
        }

        let before = await configuration.settings(forDevice: udid)
        let after: SimulatorProfileSettings
        if !before.isSlimEnabled, !enabled {
            // The first feature turned off on a stock device: every other listed one stays on.
            let others = Set(catalog.listedFeatures.map(\.id)).subtracting([feature])
            after = try await configuration.setDeviceFeatures(
                slim: true,
                enabled: others,
                reason: reason,
                forDevice: udid
            )
        } else {
            after = try await configuration.setFeature(
                feature,
                enabled: enabled,
                reason: reason,
                forDevice: udid
            )
        }
        if enabled {
            try? await configuration.clearNotice(feature: feature, forDevice: udid)
        }
        return await apply(
            from: before,
            to: after,
            udid: udid,
            runtime: runtime,
            inventory: inventory,
            catalog: catalog,
            what: feature.rawValue
        )
    }

    /// Turns every listed feature on or off at once. Hidden features stay off either way.
    @discardableResult
    public func setAllFeatures(
        enabled: Bool,
        udid: String,
        runtimeIdentifier: String,
        reason: String
    ) async throws -> SimulatorProfileState {
        guard let catalog else {
            throw TrailError(code: .capabilityUnavailable, message: "This build has no Simulator feature catalog.")
        }
        let (runtime, inventory) = try await runtimeAndInventory(runtimeIdentifier)
        let before = await configuration.settings(forDevice: udid)
        let after = try await configuration.setDeviceFeatures(
            slim: true,
            enabled: enabled ? Set(catalog.listedFeatures.map(\.id)) : [],
            reason: reason,
            forDevice: udid
        )
        return await apply(
            from: before,
            to: after,
            udid: udid,
            runtime: runtime,
            inventory: inventory,
            catalog: catalog,
            what: enabled ? "every feature on" : "every feature off"
        )
    }

    private func runtimeAndInventory(
        _ runtimeIdentifier: String
    ) async throws -> (SimulatorRuntimeDescriptor, RuntimeLaunchdInventory) {
        guard let runtime = await runtime(for: runtimeIdentifier),
              let inventory = try? inventories.inventory(
                  runtimeBuild: runtime.build,
                  runtimeRoot: runtime.rootURL
              )
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail could not read this Simulator's runtime.",
                details: [.init(key: "runtime", value: runtimeIdentifier)]
            )
        }
        return (runtime, inventory)
    }

    /// Moves a running guest from one choice to another: loads what came on, unloads what went
    /// off. A device that is down only keeps the choice, for its next boot.
    private func apply(
        from before: SimulatorProfileSettings,
        to after: SimulatorProfileSettings,
        udid: String,
        runtime: SimulatorRuntimeDescriptor,
        inventory: RuntimeLaunchdInventory,
        catalog: SimulatorFeatureCatalog,
        what: String
    ) async -> SimulatorProfileState {
        func disabled(_ settings: SimulatorProfileSettings) -> Set<String> {
            guard settings.isSlimEnabled else { return [] }
            return Set(catalog.resolve(settings.request, availableLabels: inventory.labels).desiredDisabledLabels)
        }
        let previous = disabled(before)
        let desired = disabled(after)
        let resolution = catalog.resolve(after.request, availableLabels: inventory.labels)

        guard await powerStateReader.observedState(udid: udid) == .started else {
            return states[udid] ?? SimulatorProfileState(
                condition: .stock,
                catalogVersion: catalog.version,
                runtimeBuild: runtime.build
            ).withLiveEnabledFeatures(after.enablementReasons)
        }

        let control = control(udid: udid)
        let toLoad = previous.subtracting(desired)
        if !toLoad.isEmpty {
            // While a slim boot's undo is still running, some of these are disabled; enabling a
            // label that is already enabled would be a wasted crossing.
            let stillDisabled = toLoad.intersection((try? await control.disabledLabels()) ?? [])
            if !stillDisabled.isEmpty {
                _ = await control.enable(labels: stillDisabled.sorted())
            }
            let outcome = await control.bootstrap(jobs: inventory.jobs(for: toLoad.sorted()))
            IOSSimulatorLog.runtime.debug(
                "Applied \(what, privacy: .private) on \(udid, privacy: .id): loaded=\(outcome.succeeded.count, privacy: .public) failed=\(outcome.failures.count, privacy: .public) elapsedMs=\(outcome.elapsedNanoseconds / 1_000_000, privacy: .public)"
            )
        }
        let toUnload = desired.subtracting(previous)
        if !toUnload.isEmpty {
            let outcome = await control.bootout(labels: toUnload.sorted())
            IOSSimulatorLog.runtime.debug(
                "Applied \(what, privacy: .private) on \(udid, privacy: .id): unloaded=\(outcome.succeeded.count, privacy: .public) elapsedMs=\(outcome.elapsedNanoseconds / 1_000_000, privacy: .public)"
            )
        }

        // A change is made on a running guest, so its proof is the one a live slim has: the absence
        // of a process. The store says nothing by now — the boot's undo cleared Trail's bits on
        // purpose — and judging by it would call every job lost. The device keeps its own phase.
        let judged = await SimulatorProfileReconciler(control: control).reconcile(
            desiredDisabled: desired,
            phase: .live,
            missingInRuntime: resolution.missingInRuntime,
            catalogVersion: catalog.version,
            runtimeBuild: runtime.build
        )
        let state = SimulatorProfileState(
            condition: judged.condition,
            phase: states[udid]?.phase ?? .live,
            desiredDisabled: judged.desiredDisabled,
            effectiveDisabled: judged.effectiveDisabled,
            lost: judged.lost,
            runningButDisabled: judged.runningButDisabled,
            missingInRuntime: judged.missingInRuntime,
            catalogVersion: judged.catalogVersion,
            runtimeBuild: judged.runtimeBuild
        )
        let enriched = state.withLiveEnabledFeatures(after.enablementReasons)
        record(udid: udid, state: enriched)
        // The gallery goes with the wallpaper: turned off, its extensions outlive PosterBoard and
        // are terminated; turned on, the reaper sees the gallery kept and leaves it.
        let wallpaperLabels = Set(catalog.feature(Self.wallpaperFeature)?.labels ?? [])
        if !toLoad.isDisjoint(with: wallpaperLabels) || !toUnload.isDisjoint(with: wallpaperLabels) {
            startReapingPosterGallery(udid: udid)
        }
        return enriched
    }

    static let wallpaperFeature = SimulatorProfileSettings.wallpaperFeature

    /// Loads everything back into the running guest, for this session.
    ///
    /// This is the live answer to "put it back now". It does not change the config: the next
    /// boot of this device follows the profile again, which is what `set_slim` is for.
    @discardableResult
    public func restoreStock(
        udid: String,
        runtimeIdentifier: String
    ) async throws -> SimulatorProfileState {
        guard let catalog else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This build has no Simulator feature catalog."
            )
        }
        guard let runtime = await runtime(for: runtimeIdentifier),
              let inventory = try? inventories.inventory(
                  runtimeBuild: runtime.build,
                  runtimeRoot: runtime.rootURL
              )
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail could not read this Simulator's runtime.",
                details: [.init(key: "runtime", value: runtimeIdentifier)]
            )
        }

        let control = control(udid: udid)
        // Everything the catalog knows, minus what this runtime has no job for: whatever is
        // already loaded is bootstrapped again harmlessly, and nothing of the guest's own is
        // touched.
        let labels = catalog.catalogedLabels
            .subtracting(catalog.catalogedLabels.filter(catalog.isExcluded))
            .intersection(inventory.labels)
        let stillDisabled = (try? await control.disabledLabels()) ?? []
        if !stillDisabled.isEmpty {
            _ = await control.enable(labels: stillDisabled.intersection(labels).sorted())
        }
        let outcome = await control.bootstrap(jobs: inventory.jobs(for: labels.sorted()))
        IOSSimulatorLog.runtime.notice(
            "Put \(udid, privacy: .id) back to stock for this session: loaded=\(outcome.succeeded.count, privacy: .public) failed=\(outcome.failures.count, privacy: .public)"
        )

        let state = SimulatorProfileState(
            condition: .stock,
            missingInRuntime: catalog.catalogedLabels.subtracting(inventory.labels).sorted(),
            catalogVersion: catalog.version,
            runtimeBuild: runtime.build
        )
        let enriched = await enrich(state, udid: udid)
        record(udid: udid, state: enriched)
        return enriched
    }

    /// The catalog this build ships, for a surface to show.
    public func catalogSummary() -> SimulatorProfileCatalogSummary? {
        guard let catalog else { return nil }
        return SimulatorProfileCatalogSummary(
            version: catalog.version,
            blockedRuntimeBuilds: catalog.blockedRuntimeBuilds.sorted(),
            features: catalog.features
        )
    }

    // MARK: - Recovery

    /// Undoes every slim boot a previous Trail did not finish.
    ///
    /// Runs at daemon start, before anything else touches a device. A booted device is put back
    /// through its guest; a device that is down is put back in its store.
    @discardableResult
    public func recoverPendingSlimBoots() async -> [SlimJournalRecovery] {
        var recoveries: [SlimJournalRecovery] = []
        for entry in journal.entries() {
            recoveries.append(await recover(entry))
        }
        return recoveries
    }

    private func recover(_ entry: SlimJournalEntry) async -> SlimJournalRecovery {
        guard !entry.mutation.isEmpty else {
            try? journal.clear(udid: entry.udid)
            return SlimJournalRecovery(udid: entry.udid, outcome: .alreadyClean)
        }

        if await powerStateReader.observedState(udid: entry.udid) == .started {
            let outcome = await control(udid: entry.udid).enable(labels: entry.mutation.disabledLabels)
            guard outcome.isComplete else {
                return SlimJournalRecovery(
                    udid: entry.udid,
                    outcome: .failed,
                    failures: outcome.failures
                )
            }
            try? journal.clear(udid: entry.udid)
            IOSSimulatorLog.runtime.notice(
                "Undid a slim boot left behind on the booted Simulator \(entry.udid, privacy: .id)."
            )
            return SlimJournalRecovery(udid: entry.udid, outcome: .enabledInRunningGuest)
        }

        let store = SimulatorOverrideStore(udid: entry.udid, rootDirectory: overrideStoreRoot)
        do {
            let changed = try store.revert(entry.mutation)
            try journal.clear(udid: entry.udid)
            if changed {
                IOSSimulatorLog.runtime.notice(
                    "Took Trail's overrides back out of the shut-down Simulator \(entry.udid, privacy: .id)."
                )
            }
            return SlimJournalRecovery(
                udid: entry.udid,
                outcome: changed ? .revertedInStore : .alreadyClean
            )
        } catch {
            IOSSimulatorLog.runtime.notice(
                "Could not undo the slim boot left on \(entry.udid, privacy: .id); it stays journaled. cause=\(error: error)"
            )
            return SlimJournalRecovery(
                udid: entry.udid,
                outcome: .failed,
                failures: [.init(target: entry.udid, reason: String(describing: error))]
            )
        }
    }

    // MARK: - Plumbing

    private func record(udid: String, state: SimulatorProfileState) {
        states[udid] = state
    }

    /// Adds what this person turned back on for this device, with why.
    private func enrich(
        _ state: SimulatorProfileState,
        udid: String
    ) async -> SimulatorProfileState {
        let settings = await configuration.settings(forDevice: udid)
        guard !settings.enablementReasons.isEmpty else { return state }
        return state.withLiveEnabledFeatures(settings.enablementReasons)
    }

    private func control(udid: String) -> SimulatorLaunchdControl {
        SimulatorLaunchdControl(
            udid: udid,
            xcrunPath: xcrunPath,
            commandExecutor: commandExecutor,
            callTimeoutNanoseconds: commandTimeoutNanoseconds
        )
    }

    /// Runtime roots come from simctl because they are cryptex mounts whose path changes with
    /// every runtime update; they are read once per process.
    private func runtime(for identifier: String) async -> SimulatorRuntimeDescriptor? {
        if let runtimesByIdentifier { return runtimesByIdentifier[identifier] }
        do {
            let result = try await commandExecutor.run(
                SimulatorCommand(
                    executable: xcrunPath,
                    arguments: ["simctl", "list", "runtimes", "--json"]
                ),
                timeoutNanoseconds: commandTimeoutNanoseconds
            )
            guard result.termination.succeeded else {
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "Could not list the iOS Simulator runtimes.",
                    retryable: true
                )
            }
            let descriptors = try SimulatorRuntimeCatalogParser()
                .parse(Data(result.standardOutput.utf8))
            let byIdentifier = Dictionary(
                descriptors.map { ($0.identifier, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            runtimesByIdentifier = byIdentifier
            return byIdentifier[identifier]
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Could not resolve the Simulator runtime \(identifier, privacy: .private); the device stays stock. cause=\(error: error)"
            )
            return nil
        }
    }
}

/// The profile operations the daemon's surfaces reach, on the one adapter that has them.
///
/// Each one resolves the device's runtime itself: a surface asks about a device, not about a
/// runtime, and the answer must be the same from the CLI, the MCP and the Desktop.
extension IOSSimulatorAdapter: SimulatorProfileOperating {
    public func simulatorProfileCatalog() async -> SimulatorProfileCatalogSummary? {
        await slimService.catalogSummary()
    }

    public func simulatorProfileProcessIDs(_ deviceID: DeviceID) async -> Set<Int32> {
        await slimService.profileProcessIDs(udid: deviceID.nativeIdentifier)
    }

    public func simulatorProfileState(_ deviceID: DeviceID) async -> SimulatorProfileState? {
        await slimService.state(udid: deviceID.nativeIdentifier)
    }

    public func slimRunningSimulator(_ deviceID: DeviceID) async throws -> SimulatorProfileState {
        let device = try await resolveDevice(deviceID)
        guard device.observedState == .started else {
            throw TrailError(
                code: .deviceNotReady,
                message: "Slimming a running Simulator needs it booted.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard let state = await slimService.slimRunningDevice(
            udid: deviceID.nativeIdentifier,
            runtimeIdentifier: device.runtime
        ) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Simulator's profile leaves nothing to turn off.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return state
    }

    public func setSimulatorFeature(
        _ feature: SimulatorFeatureID,
        enabled: Bool,
        reason: String,
        on deviceID: DeviceID
    ) async throws -> SimulatorProfileState {
        let device = try await resolveDevice(deviceID)
        return try await slimService.changeFeature(
            feature,
            enabled: enabled,
            udid: deviceID.nativeIdentifier,
            runtimeIdentifier: device.runtime,
            reason: reason
        )
    }

    public func restoreSimulatorStock(_ deviceID: DeviceID) async throws -> SimulatorProfileState {
        let device = try await resolveDevice(deviceID)
        return try await slimService.restoreStock(
            udid: deviceID.nativeIdentifier,
            runtimeIdentifier: device.runtime
        )
    }

    public func simulatorHomeLayout(_ deviceID: DeviceID) async -> SimulatorHomeLayoutStatus? {
        guard deviceID.namespace == .iOSSimulator else { return nil }
        return await slimService.homeLayoutStatusMeasured(udid: deviceID.nativeIdentifier)
    }

    public func cancelSimulatorHomeLayoutChange(on deviceID: DeviceID) async throws -> SimulatorHomeLayoutStatus {
        _ = try await resolveDevice(deviceID)
        return try await slimService.cancelHomeLayoutChange(udid: deviceID.nativeIdentifier)
    }

    public func setAllSimulatorFeatures(
        enabled: Bool,
        reason: String,
        on deviceID: DeviceID
    ) async throws -> SimulatorProfileState? {
        let device = try await resolveDevice(deviceID)
        return try await slimService.setAllFeatures(
            enabled: enabled,
            udid: deviceID.nativeIdentifier,
            runtimeIdentifier: device.runtime,
            reason: reason
        )
    }

    public func simulatorAppFeatureEvidence(
        bundleID: String,
        on deviceID: DeviceID
    ) async throws -> [SimulatorAppFeatureEvidence] {
        _ = try await resolveDevice(deviceID)
        let result = try await commandExecutor.run(
            SimulatorCommand(
                executable: "/usr/bin/xcrun",
                arguments: ["simctl", "get_app_container", deviceID.nativeIdentifier, bundleID, "app"]
            ),
            timeoutNanoseconds: 20_000_000_000
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .invalidArgument,
                message: "This app is not installed on the Simulator.",
                details: [
                    .init(key: "bundleId", value: bundleID),
                    .init(key: "deviceId", value: deviceID.rawValue),
                ]
            )
        }
        let path = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        return await SimulatorAppFeatureInference(commandExecutor: commandExecutor)
            .inspect(bundleURL: URL(fileURLWithPath: path, isDirectory: true))
    }

    public func requestSimulatorHomeLayoutChange(
        _ change: SimulatorHomeLayoutChange,
        on deviceID: DeviceID
    ) async throws -> SimulatorHomeLayoutStatus {
        _ = try await resolveDevice(deviceID)
        return try await slimService.requestHomeLayoutChange(change, udid: deviceID.nativeIdentifier)
    }

    public func measureSimulator(
        _ deviceID: DeviceID,
        topCount: Int
    ) async -> SimulatorProfileMeasurement? {
        let sample = LaunchdSimProcessSampler().sample(
            udid: deviceID.nativeIdentifier,
            topCount: topCount
        )
        let pressure = LaunchdSimProcessSampler.hostPressure()
        guard let sample else {
            return SimulatorProfileMeasurement(
                processCount: nil,
                physicalFootprintBytes: nil,
                hostLoadAverage1m: pressure.loadAverage1m,
                hostSwapUsedBytes: pressure.swapUsedBytes
            )
        }
        return SimulatorProfileMeasurement(
            processCount: sample.processCount,
            physicalFootprintBytes: sample.physicalFootprintBytes,
            heaviest: sample.heaviest.map {
                SimulatorProcessEntry(
                    pid: $0.pid,
                    name: $0.name,
                    physicalFootprintBytes: $0.physicalFootprintBytes
                )
            },
            hostLoadAverage1m: sample.hostLoadAverage1m,
            hostSwapUsedBytes: sample.hostSwapUsedBytes
        )
    }
}
