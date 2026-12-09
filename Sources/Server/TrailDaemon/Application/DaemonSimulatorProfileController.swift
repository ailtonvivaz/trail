import Foundation
import Synchronization
import TrailRuntime
import TrailTools

/// What a surface gets back when it asks about, or changes, a Simulator profile.
struct DaemonSimulatorProfileReport: Sendable {
    let config: SimulatorProfileConfig
    let deviceID: DeviceID?
    let settings: SimulatorProfileSettings?
    let state: SimulatorProfileState?
    let notices: [SimulatorFeatureNotice]
    /// The home screen layout, when the platform can read one for this device.
    var homeLayout: SimulatorHomeLayoutStatus?
    /// What one installed app declares about the features it uses, when a surface asked.
    var application: (bundleID: String, evidence: [SimulatorAppFeatureEvidence])?
}

/// The one place the CLI, the MCP and the Desktop reach for a Simulator's profile.
///
/// Config lives in the store and needs no device; the live half — unloading a profile's jobs,
/// turning a feature on, putting everything back — belongs to the platform that has it. A host
/// or a device without that platform answers `stock` out loud rather than pretending.
struct DaemonSimulatorProfileController: Sendable {
    private let store: any SimulatorProfileConfiguring
    private let operations: (any SimulatorProfileOperating)?
    private let changeSignal = ChangeSignal<DeviceID>()
    private let exits = ProcessExits()

    /// Signals after every change made through this controller (the `simulatorServices` topic
    /// re-reads on it) and when a job the profile keeps off exits by itself: the processes of the
    /// last read are watched (`exits`). The device booting or shutting down has no signal here
    /// (`recoveries` and the safety interval cover it).
    func changes(for deviceID: DeviceID) -> AsyncStream<Void> {
        ChangeSignals.merged([changeSignal.changes(for: deviceID), exits.watcher(for: deviceID).changes()])
    }

    /// One exit watcher per device; its watched set is replaced by every read.
    private final class ProcessExits: Sendable {
        private let watchers = Mutex<[DeviceID: ProcessExitWatcher]>([:])

        func watcher(for deviceID: DeviceID) -> ProcessExitWatcher {
            watchers.withLock { watchers in
                if let existing = watchers[deviceID] { return existing }
                let created = ProcessExitWatcher(label: "simulator-services.\(deviceID.nativeIdentifier)")
                watchers[deviceID] = created
                return created
            }
        }
    }

    private func changed(_ deviceID: DeviceID?) {
        if let deviceID { changeSignal.notify(deviceID) } else { changeSignal.notifyAll() }
    }

    init(
        store: any SimulatorProfileConfiguring,
        operations: (any SimulatorProfileOperating)?
    ) {
        self.store = store
        self.operations = operations
    }

    func catalog() async throws -> SimulatorProfileCatalogSummary {
        guard let summary = await operations?.simulatorProfileCatalog() else {
            throw Self.unsupportedPlatform()
        }
        return summary
    }

    /// The report, plus what `bundleID`'s bundle declares. An app Trail cannot read answers no
    /// evidence rather than failing the whole read.
    func report(deviceID: DeviceID?, bundleID: String?) async throws -> DaemonSimulatorProfileReport {
        // A physical iPhone has no Simulator profile: its services are the device's own, never Trail's to switch.
        if let deviceID, deviceID.namespace != .iOSSimulator { throw Self.unsupportedPlatform() }
        var report = await report(deviceID: deviceID)
        guard let deviceID, let bundleID, let operations else { return report }
        let evidence = try await operations.simulatorAppFeatureEvidence(bundleID: bundleID, on: deviceID)
        report.application = (bundleID, evidence)
        return report
    }

    func report(deviceID: DeviceID?) async -> DaemonSimulatorProfileReport {
        let config = await store.configuration()
        guard let deviceID else {
            return DaemonSimulatorProfileReport(
                config: config,
                deviceID: nil,
                settings: nil,
                state: nil,
                notices: []
            )
        }
        let udid = deviceID.nativeIdentifier
        // The jobs watched follow the last read; one that is gone drops out, a new one arms.
        exits.watcher(for: deviceID).watch(await operations?.simulatorProfileProcessIDs(deviceID) ?? [])
        return await DaemonSimulatorProfileReport(
            config: config,
            deviceID: deviceID,
            settings: config.settings(forDevice: udid),
            state: profileState(deviceID: deviceID),
            notices: store.notices(forDevice: udid),
            homeLayout: operations?.simulatorHomeLayout(deviceID)
        )
    }

    func measure(
        deviceID: DeviceID,
        topCount: Int
    ) async throws -> SimulatorProfileMeasurement {
        guard let operations else { throw Self.unsupportedPlatform() }
        guard let measurement = await operations.measureSimulator(deviceID, topCount: topCount)
        else {
            throw Self.unsupportedPlatform()
        }
        return measurement
    }

    // MARK: - Changes

    func setSlim(enabled: Bool, deviceID: DeviceID?) async throws -> DaemonSimulatorProfileReport {
        defer { changed(deviceID) }
        _ = try await store.setSlim(enabled: enabled, forDevice: deviceID?.nativeIdentifier)
        return await report(deviceID: deviceID)
    }

    /// Every listed feature on or off at once; the platform applies it live when the device runs.
    func setAll(
        enabled: Bool,
        reason: String,
        deviceID: DeviceID
    ) async throws -> DaemonSimulatorProfileReport {
        defer { changed(deviceID) }
        guard let operations else { throw Self.unsupportedPlatform() }
        _ = try await operations.setAllSimulatorFeatures(enabled: enabled, reason: reason, on: deviceID)
        return await report(deviceID: deviceID)
    }

    func cancelHomeLayoutChange(deviceID: DeviceID) async throws -> DaemonSimulatorProfileReport {
        defer { changed(deviceID) }
        guard let operations else { throw Self.unsupportedPlatform() }
        _ = try await operations.cancelSimulatorHomeLayoutChange(on: deviceID)
        return await report(deviceID: deviceID)
    }

    func resetDevice(_ deviceID: DeviceID) async throws -> DaemonSimulatorProfileReport {
        defer { changed(deviceID) }
        _ = try await store.resetDevice(deviceID.nativeIdentifier)
        return await report(deviceID: deviceID)
    }

    /// The platform owns this write, not the controller: turning a feature on means moving the
    /// jobs between the profile before the change and the profile after it, so whoever computes
    /// that difference has to be the one that records the choice.
    func setFeature(
        _ feature: SimulatorFeatureID,
        enabled: Bool,
        reason: String,
        deviceID: DeviceID
    ) async throws -> DaemonSimulatorProfileReport {
        defer { changed(deviceID) }
        guard let operations else { throw Self.unsupportedPlatform() }
        _ = try await operations.setSimulatorFeature(
            feature,
            enabled: enabled,
            reason: reason,
            on: deviceID
        )
        return await report(deviceID: deviceID)
    }

    func slimNow(deviceID: DeviceID) async throws -> DaemonSimulatorProfileReport {
        defer { changed(deviceID) }
        guard let operations else { throw Self.unsupportedPlatform() }
        _ = try await operations.slimRunningSimulator(deviceID)
        return await report(deviceID: deviceID)
    }

    func restoreStock(deviceID: DeviceID) async throws -> DaemonSimulatorProfileReport {
        defer { changed(deviceID) }
        guard let operations else { throw Self.unsupportedPlatform() }
        _ = try await operations.restoreSimulatorStock(deviceID)
        return await report(deviceID: deviceID)
    }

    /// Records a home screen change for the next boot Trail does. Only the person asks for one.
    func requestHomeLayoutChange(
        _ change: SimulatorHomeLayoutChange,
        deviceID: DeviceID
    ) async throws -> DaemonSimulatorProfileReport {
        defer { changed(deviceID) }
        guard let operations else { throw Self.unsupportedPlatform() }
        _ = try await operations.requestSimulatorHomeLayoutChange(change, on: deviceID)
        return await report(deviceID: deviceID)
    }

    private func profileState(deviceID: DeviceID) async -> SimulatorProfileState? {
        guard deviceID.namespace == .iOSSimulator else {
            // Android has no equivalent that is safe to do to someone's AVD, and saying so is
            // better than an empty field (the asymmetry stays visible).
            return .unmanaged
        }
        return await operations?.simulatorProfileState(deviceID)
    }

    private static func unsupportedPlatform() -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "Simulator profiles are an iOS Simulator capability of this host."
        )
    }
}
