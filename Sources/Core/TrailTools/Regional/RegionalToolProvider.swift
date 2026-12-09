import Synchronization
import TrailLogging
import TrailRuntime

/// Native access to a device's language, region, time zone and time.
///
/// Providers read the settings from the device every time (the device's own Settings, the CLI or
/// an agent may change them) and apply an already validated, normalized change set as one step,
/// restarting the home screen when the platform needs it. Reopening the app under test is the
/// toolbox's, after the ordered mutation: a launch is itself an ordered mutation of the Session.
public protocol RegionalToolProvider: ToolProvider {
    func regionalSettings(for context: ToolSessionContext) async throws -> RegionalSettings

    /// Refuses what this device cannot take, from what `current` already says of it (its capabilities
    /// and lists), before anything is written. `applyRegionalChanges` runs the same rules and the
    /// toolbox's preview (`--dry-run`) calls this, so a preview never promises what the change refuses.
    /// `changes` are normalized and hold only what differs from the device.
    func validateRegionalChanges(_ changes: RegionalChanges, current: RegionalSettings) throws

    /// Applies `changes` (validated against `current`, nothing unchanged left in them) and reports
    /// whether it restarted the home screen, which ends the apps that were running.
    func applyRegionalChanges(
        _ changes: RegionalChanges,
        current: RegionalSettings,
        for context: ToolSessionContext
    ) async throws -> RegionalProviderOutcome
}

public extension RegionalToolProvider {
    /// A platform whose only limits are the capabilities (`RegionalValidation.validated`) has nothing more to refuse.
    func validateRegionalChanges(_ changes: RegionalChanges, current: RegionalSettings) throws {}
}

/// What a provider did to the device beyond the settings themselves.
public struct RegionalProviderOutcome: Hashable, Sendable {
    public let restartedHomeScreen: Bool

    public init(restartedHomeScreen: Bool) {
        self.restartedHomeScreen = restartedHomeScreen
    }

    public static let immediate = RegionalProviderOutcome(restartedHomeScreen: false)
}

private let regionalLogger = TrailLogger(.tools, "regional")

public extension TrailToolbox {
    func regionalSettings(using access: DeviceSessionAccess) async throws -> RegionalSettingsResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let settings = try await regionalProvider(for: context).regionalSettings(for: context)
        try Task.checkCancellation()
        return RegionalSettingsResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            settings: settings
        )
    }

    /// What applying `changes` would do, without touching the device: validates them, drops
    /// what the device already has and predicts the effect. The Desktop's footer, the CLI's
    /// `--dry-run` and the MCP tool all read it from here.
    func previewRegionalChanges(
        _ changes: RegionalChanges,
        using access: DeviceSessionAccess
    ) async throws -> RegionalPreviewResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try regionalProvider(for: context)
        let current = try await provider.regionalSettings(for: context)
        let pending = Self.dropUnchanged(
            try RegionalValidation.validated(changes, for: current.capabilities),
            current: current
        )
        // What the device refuses on apply (a region it does not list for the language, a time zone
        // it does not let Trail change…) is refused here too, by the provider's own rules.
        if !pending.isEmpty {
            try provider.validateRegionalChanges(pending, current: current)
        }
        return RegionalPreviewResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            settings: current,
            pending: pending,
            effect: pending.isEmpty ? .immediate : RegionalEffect.predict(current: current, changes: pending)
        )
    }

    /// Validates and applies `changes` as one ordered mutation, reopens the selected app when the
    /// change needs it and the app was running, then reads the settings back. A change set equal
    /// to what the device already has touches nothing.
    ///
    /// `relaunchArguments` are the launch arguments the app reopens with (the Desktop keeps them
    /// per app; the CLI and MCP pass their own).
    func applyRegionalChanges(
        _ changes: RegionalChanges,
        relaunchArguments: [String] = [],
        using access: DeviceSessionAccess
    ) async throws -> RegionalMutationResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try regionalProvider(for: context)
        let current = try await provider.regionalSettings(for: context)
        let pending = Self.dropUnchanged(
            try RegionalValidation.validated(changes, for: current.capabilities),
            current: current
        )
        guard !pending.isEmpty else {
            return RegionalMutationResult(
                deviceID: context.deviceID,
                sessionID: context.sessionID,
                generation: context.generation,
                settings: current,
                pending: pending,
                effect: .immediate,
                receipt: .immediate
            )
        }
        let effect = RegionalEffect.predict(current: current, changes: pending)
        let running = effect.relaunchesApplication ? await Self.runningSelectedApplication(access) : nil
        let outcome = Mutex<RegionalProviderOutcome?>(nil)
        _ = try await access.performOrderedMutation(label: "tools.regional.apply") {
            let done = try await provider.applyRegionalChanges(pending, current: current, for: context)
            outcome.withLock { $0 = done }
        }
        guard let outcome = outcome.withLock({ $0 }) else {
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "The regional change ran but reported no outcome."
            )
        }
        var relaunched: String?
        if let running {
            relaunched = await Self.relaunch(running, arguments: relaunchArguments, access: access)
        }
        try Task.checkCancellation()
        let settings = try await provider.regionalSettings(for: context)
        return RegionalMutationResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            settings: settings,
            pending: pending,
            effect: effect,
            receipt: RegionalApplyReceipt(
                restartedHomeScreen: outcome.restartedHomeScreen,
                relaunchedApplicationID: relaunched
            )
        )
    }

    /// Reopens `applicationID`; the settings are already applied, so a failure is reported as
    /// "not reopened" (nil) instead of failing the change. One retry: a home screen that just
    /// restarted can refuse the first launch.
    private static func relaunch(
        _ applicationID: String,
        arguments: [String],
        access: DeviceSessionAccess
    ) async -> String? {
        let options = ApplicationLaunchOptions(relaunch: true, arguments: arguments)
        for attempt in 1...2 {
            do {
                _ = try await access.launchApplication(applicationID, options: options)
                return applicationID
            } catch {
                regionalLogger.notice(
                    "Could not reopen the app after a regional change app=\(applicationID, privacy: .hash) attempt=\(attempt, privacy: .public) cause=\(error: error)"
                )
                if attempt == 1 {
                    do {
                        try await Task.sleep(for: .seconds(1))
                    } catch {
                        regionalLogger.debug("Reopen retry cancelled app=\(applicationID, privacy: .hash)")
                        return nil
                    }
                }
            }
        }
        return nil
    }

    /// The selected app when it is running (on screen or in the background); nil when none is
    /// selected, it is not running, or the Session cannot tell.
    private static func runningSelectedApplication(_ access: DeviceSessionAccess) async -> String? {
        let snapshot: ApplicationContextSnapshot
        do {
            snapshot = try await access.applicationContextSnapshot()
        } catch {
            regionalLogger.debug(
                "No application context; the app will not reopen device=\(access.deviceID.rawValue, privacy: .id) cause=\(error: error)"
            )
            return nil
        }
        guard let applicationID = snapshot.selectedApplicationID else { return nil }
        let presence = snapshot.applicationPresence?.targetApplicationID == applicationID
            ? snapshot.applicationPresence?.presence
            : nil
        switch presence {
        case .foreground, .visible, .obscured, .background:
            return applicationID
        case .notRunning, .unknown, nil:
            // Unknown is not proof the app ran: reopening it would start an app nobody opened.
            regionalLogger.debug(
                "Selected app not known to run; not reopening app=\(applicationID, privacy: .hash) presence=\(presence.map(\.rawValue) ?? "none", privacy: .private)"
            )
            return nil
        }
    }

    /// Keeps only what differs from the device, so an unchanged field never restarts anything.
    internal static func dropUnchanged(_ changes: RegionalChanges, current: RegionalSettings) -> RegionalChanges {
        RegionalChanges(
            languages: changes.languages == current.languages ? nil : changes.languages,
            region: changes.region == current.region ? nil : changes.region,
            timeZone: changes.timeZone == current.timeZone ? nil : changes.timeZone,
            clock: changes.clock == current.clock ? nil : changes.clock
        )
    }

    private func regionalProvider(for context: ToolSessionContext) throws -> any RegionalToolProvider {
        let provider = try provider(for: context)
        guard let regional = provider as? any RegionalToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not implement language, region and time.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "capability", value: ToolCapabilityID.regional.rawValue),
                ]
            )
        }
        return regional
    }
}
