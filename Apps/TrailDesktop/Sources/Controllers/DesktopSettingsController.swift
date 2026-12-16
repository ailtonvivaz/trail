import AppKit
import Foundation
import Observation
import TrailClient
import TrailLogging

/// Owns state for Trail Desktop's Settings window across General, Platforms and Agents.
/// Each piece delegates to the feature that owns it (`SMAppService`, the daemon's quit settings,
/// `DaemonSimulatorProfileStore`, `TrailAgentIntegration`) — no generic settings store.
@MainActor
@Observable
final class DesktopSettingsController {
    // MARK: General

    private(set) var launchAtLoginStatus: DesktopLaunchAtLoginStatus = .disabled
    private(set) var launchAtLoginError: LocalizedStringResource?

    /// What quitting does, as the daemon last pushed it (`quitSettings` topic). Until the first
    /// value arrives, and while the daemon is away, the defaults or the last value received.
    private(set) var quitSettings: TrailQuitSettings = .default
    /// A change sent and not answered yet; the controls show it meanwhile.
    private(set) var pendingQuitSettings: TrailQuitSettings?
    private(set) var quitSettingsError: LocalizedStringResource?

    /// What the controls show: the change in flight, else the daemon's value.
    var shownQuitSettings: TrailQuitSettings { pendingQuitSettings ?? quitSettings }

    /// What Captures do, as the daemon last pushed it (`captureSettings` topic): the device's sound in a video,
    /// the reminder's silence and the macOS System Audio Recording permission.
    private(set) var captureSettings: TrailCaptureSettings = .default
    /// A change sent and not answered yet; the controls show it meanwhile.
    private(set) var pendingRecordsDeviceSound: Bool?
    private(set) var captureSettingsError: LocalizedStringResource?

    /// What the toggle shows: the change in flight, else the daemon's value.
    var shownRecordsDeviceSound: Bool { pendingRecordsDeviceSound ?? captureSettings.recordsDeviceSound }

    /// The setting is on and macOS denies System Audio Recording: the denied row shows under the toggle.
    var isSystemAudioDenied: Bool {
        shownRecordsDeviceSound && captureSettings.systemAudioPermission == .denied
    }

    // MARK: Platforms (iOS slim-boot default + Android frame repair)

    private(set) var globalSimulatorSlimEnabled: Bool?
    private(set) var pendingSimulatorSlim: Bool?
    private(set) var simulatorSlimError: LocalizedStringResource?
    private(set) var repairingFrameDeviceIDs: Set<String> = []
    private(set) var repairedFrameDeviceIDs: Set<String> = []
    private(set) var frameRepairError: LocalizedStringResource?
    /// "Turn on Wi-Fi when a device is plugged in": nil until the daemon says it.
    private(set) var turnsOnWirelessWhenPlugged: Bool?
    private(set) var pendingWirelessOnPlug: Bool?
    /// Bumped per change request: only the latest request's answer may apply or clear the pending value.
    private var wirelessOnPlugGeneration: UInt64 = 0
    private(set) var wirelessOnPlugError: LocalizedStringResource?

    // MARK: Agents

    private(set) var agentSnapshots: [DesktopAgentIntegrationSnapshot] = []
    private(set) var pendingAgentToggles: [DesktopAgentKind: Bool] = [:]
    private(set) var busyAgentActions: Set<DesktopAgentKind> = []
    private(set) var agentActionError: String?
    /// Which groups of tools the agents get; follows the daemon's `toolsets` topic.
    let toolsets: ToolsetsSettingsController

    /// The `trail` command link, from the daemon's `commandLink` topic; `nil` until it says.
    private(set) var commandLink: CommandLinkState?
    private(set) var commandLinkBusy = false
    /// The line that puts the link's folder on this app's `PATH` (its own fact, not in the topic);
    /// `nil` when it is already there.
    private(set) var commandLinkPathHint: String?

    var manualMCPConfiguration: DesktopManualMCPConfiguration {
        DesktopManualMCPConfiguration(executablePath: agentService.trailExecutablePath)
    }

    private let launchAtLoginService: any DesktopLaunchAtLoginServicing
    private let simulatorProfileService: (any DesktopGlobalSimulatorProfileServicing)?
    private let frameRepairService: (any DesktopDeviceFrameRepairServicing)?
    private let physicalPreferencesService: (any DesktopPhysicalDevicePreferencesServicing)?
    private let quitSettingsService: (any DesktopQuitSettingsServicing)?
    private var quitSettingsFollow: Task<Void, Never>?
    private let captureSettingsService: (any DesktopCaptureSettingsServicing)?
    private var captureSettingsFollow: Task<Void, Never>?
    private let agentService: any DesktopAgentIntegrationServicing
    private var agentObservationTask: Task<Void, Never>?
    private var physicalPreferencesTask: Task<Void, Never>?
    private let commandLinkService: (any DesktopCommandLinkServicing)?
    private var commandLinkObservationTask: Task<Void, Never>?

    init(
        launchAtLoginService: any DesktopLaunchAtLoginServicing = SystemLaunchAtLoginService(),
        simulatorProfileService: (any DesktopGlobalSimulatorProfileServicing)? = nil,
        frameRepairService: (any DesktopDeviceFrameRepairServicing)? = nil,
        physicalPreferencesService: (any DesktopPhysicalDevicePreferencesServicing)? = nil,
        quitSettingsService: (any DesktopQuitSettingsServicing)? = nil,
        captureSettingsService: (any DesktopCaptureSettingsServicing)? = nil,
        toolsetsService: (any DesktopToolsetsServicing)? = nil,
        agentService: any DesktopAgentIntegrationServicing = TrailDesktopAgentIntegrationService(),
        commandLinkService: (any DesktopCommandLinkServicing)? = nil
    ) {
        self.launchAtLoginService = launchAtLoginService
        self.simulatorProfileService = simulatorProfileService
        self.frameRepairService = frameRepairService
        self.physicalPreferencesService = physicalPreferencesService
        self.quitSettingsService = quitSettingsService
        self.captureSettingsService = captureSettingsService
        self.toolsets = ToolsetsSettingsController(service: toolsetsService)
        self.agentService = agentService
        self.commandLinkService = commandLinkService
        self.launchAtLoginStatus = launchAtLoginService.status()
        self.agentSnapshots = agentService.snapshots()
    }

    // MARK: Lifecycle

    /// Who has the controller running now. The follows (agents' files, command link) start with the
    /// first owner and stop when the last one leaves, so the Settings window and the onboarding can
    /// share it without one closing under the other.
    private(set) var activeOwners: Set<DesktopSettingsOwner> = []

    /// Starts following for `owner`. Repeating it for the same owner only refreshes: an owner is in or out,
    /// not counted, since a window becomes key many times before it closes.
    func activate(owner: DesktopSettingsOwner) {
        activeOwners.insert(owner)
        refreshLaunchAtLogin()
        refreshAgents()
        startObservingAgents()
        startObservingCommandLink()
        Task { await refreshGlobalSimulatorProfile() }
        startFollowingPhysicalPreferences()
    }

    /// `owner` is done; the follows stop only when no owner is left.
    func deactivate(owner: DesktopSettingsOwner) {
        activeOwners.remove(owner)
        guard activeOwners.isEmpty else { return }
        agentObservationTask?.cancel()
        agentObservationTask = nil
        commandLinkObservationTask?.cancel()
        commandLinkObservationTask = nil
    }

    // MARK: General actions

    func refreshLaunchAtLogin() {
        launchAtLoginStatus = launchAtLoginService.status()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            try launchAtLoginService.setEnabled(enabled)
            launchAtLoginStatus = launchAtLoginService.status()
        } catch {
            DesktopLog.application.debug(
                "Could not update Launch at Login enabled=\(enabled, privacy: .public) code=\(error: error)"
            )
            launchAtLoginStatus = launchAtLoginService.status()
            launchAtLoginError = "settings.general.launch_at_login.error"
        }
    }

    func openLoginItemsSettings() {
        launchAtLoginService.openLoginItemsSettings()
    }

    // MARK: Quit settings

    /// Follows the daemon's `quitSettings` for the app's life: ⌘Q reads it without asking.
    /// The client reconnects by itself; a follow that ended is reopened by the next call.
    func startFollowingQuitSettings() {
        guard quitSettingsFollow == nil, let quitSettingsService else { return }
        quitSettingsFollow = Task { [weak self] in
            do {
                for try await observed in await quitSettingsService.observeQuitSettings() {
                    guard case let .value(settings) = observed else { continue }
                    guard let self else { return }
                    self.quitSettings = settings
                }
            } catch is CancellationError {
                DesktopLog.runtime.debug("Quit settings follow cancelled")
            } catch {
                DesktopLog.runtime.debug("Quit settings follow ended error=\(error: error)")
            }
            self?.quitSettingsFollow = nil
        }
    }

    func setKeepInMenuBar(_ keep: Bool) {
        changeQuitSettings(keepInMenuBar: keep, devicesOnQuit: nil)
    }

    func setQuitDevicesPolicy(_ policy: TrailQuitDevicesPolicy) {
        changeQuitSettings(keepInMenuBar: nil, devicesOnQuit: policy)
    }

    private func changeQuitSettings(keepInMenuBar: Bool?, devicesOnQuit: TrailQuitDevicesPolicy?) {
        guard let quitSettingsService else { return }
        var pending = shownQuitSettings
        if let keepInMenuBar { pending.keepInMenuBar = keepInMenuBar }
        if let devicesOnQuit { pending.devicesOnQuit = devicesOnQuit }
        guard pending != shownQuitSettings else { return }
        pendingQuitSettings = pending
        quitSettingsError = nil
        Task {
            do {
                let updated = try await quitSettingsService.changeQuitSettings(
                    keepInMenuBar: keepInMenuBar,
                    devicesOnQuit: devicesOnQuit
                )
                quitSettings = updated
            } catch is CancellationError {
                DesktopLog.runtime.debug("Quit settings change cancelled")
            } catch {
                quitSettingsError = "settings.general.quit.error"
                DesktopLog.runtime.debug("Quit settings change failed code=\(error: error)")
            }
            if pendingQuitSettings == pending { pendingQuitSettings = nil }
        }
    }

    // MARK: Capture settings

    /// Follows the daemon's `captureSettings` for the app's life: the Recording reminder reads it without asking,
    /// and the Settings toggle and the permission row follow a change made anywhere (CLI, MCP, another Desktop).
    func startFollowingCaptureSettings() {
        guard captureSettingsFollow == nil, let captureSettingsService else { return }
        captureSettingsFollow = Task { [weak self] in
            do {
                for try await observed in await captureSettingsService.observeCaptureSettings() {
                    guard case let .value(settings) = observed else { continue }
                    guard let self else { return }
                    self.captureSettings = settings
                }
            } catch is CancellationError {
                DesktopLog.runtime.debug("Capture settings follow cancelled")
            } catch {
                DesktopLog.runtime.debug("Capture settings follow ended error=\(error: error)")
            }
            self?.captureSettingsFollow = nil
        }
    }

    /// Turning it on from off is the gesture that makes macOS ask for System Audio Recording.
    func setRecordsDeviceSound(_ enabled: Bool) {
        guard enabled != shownRecordsDeviceSound else { return }
        pendingRecordsDeviceSound = enabled
        captureSettingsError = nil
        Task {
            do {
                try await changeCaptureSettings(recordsDeviceSound: enabled, soundReminderSuppressed: nil)
            } catch is CancellationError {
                DesktopLog.runtime.debug("Capture settings change cancelled")
            } catch {
                captureSettingsError = "settings.general.recording.error"
                DesktopLog.runtime.debug("Capture settings change failed code=\(error: error)")
            }
            if pendingRecordsDeviceSound == enabled { pendingRecordsDeviceSound = nil }
        }
    }

    /// The change the Recording reminder's alert makes; throws what the daemon answers.
    func changeCaptureSettings(recordsDeviceSound: Bool?, soundReminderSuppressed: Bool?) async throws {
        guard let captureSettingsService else { return }
        captureSettings = try await captureSettingsService.changeCaptureSettings(
            recordsDeviceSound: recordsDeviceSound,
            soundReminderSuppressed: soundReminderSuppressed
        )
    }

    /// Opens macOS Privacy & Security, where the person allows Trail to record system audio again.
    func openSystemAudioSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"),
              NSWorkspace.shared.open(url)
        else {
            DesktopLog.runtime.debug("Could not open macOS Privacy & Security settings for System Audio Recording")
            return
        }
    }

    // MARK: Platforms actions

    func refreshGlobalSimulatorProfile() async {
        guard let simulatorProfileService else { return }
        do {
            let profile = try await simulatorProfileService.globalSimulatorProfile()
            globalSimulatorSlimEnabled = profile.slimEnabled
            simulatorSlimError = nil
        } catch is CancellationError {
            DesktopLog.runtime.debug("Global simulator profile read cancelled")
        } catch {
            DesktopLog.runtime.debug(
                "Global simulator profile read failed code=\(error: error)"
            )
        }
    }

    func setGlobalSimulatorSlim(_ enabled: Bool) {
        guard let simulatorProfileService else { return }
        pendingSimulatorSlim = enabled
        simulatorSlimError = nil
        Task {
            do {
                let updated = try await simulatorProfileService.setGlobalSimulatorSlim(enabled: enabled)
                globalSimulatorSlimEnabled = updated.slimEnabled
                pendingSimulatorSlim = nil
            } catch is CancellationError {
                pendingSimulatorSlim = nil
                DesktopLog.runtime.debug("Global simulator slim update cancelled")
            } catch {
                pendingSimulatorSlim = nil
                simulatorSlimError = "settings.platforms.ios.slim.error"
                DesktopLog.runtime.debug(
                    "Global simulator slim update failed enabled=\(enabled, privacy: .public) code=\(error: error)"
                )
            }
        }
    }

    func repairDeviceFrames(
        _ deviceIDs: [String],
        onCompleted: @escaping @MainActor () -> Void
    ) {
        guard let frameRepairService else { return }
        let targets = deviceIDs.filter { !repairingFrameDeviceIDs.contains($0) }
        guard !targets.isEmpty else { return }
        repairingFrameDeviceIDs.formUnion(targets)
        frameRepairError = nil
        Task {
            // Outside the loop: a cancellation that returns early must not leave the remaining ids spinning.
            defer { repairingFrameDeviceIDs.subtract(targets) }
            var anyFailed = false
            for id in targets {
                do {
                    _ = try await frameRepairService.repairDeviceFrame(deviceID: id)
                    repairedFrameDeviceIDs.insert(id)
                    repairingFrameDeviceIDs.remove(id)
                } catch is CancellationError {
                    DesktopLog.runtime.debug("Device frame repair cancelled device=\(id, privacy: .id)")
                    return
                } catch {
                    anyFailed = true
                    repairingFrameDeviceIDs.remove(id)
                    DesktopLog.runtime.debug(
                        "Device frame repair failed device=\(id, privacy: .id) code=\(error: error)"
                    )
                }
            }
            if anyFailed {
                frameRepairError = "settings.platforms.android.frame_repair_error"
            }
            onCompleted()
        }
    }

    // MARK: Agents actions

    func refreshAgents() {
        agentSnapshots = agentService.snapshots()
    }

    /// Start-up rule: agents connected to this Trail get their outdated skills without a click.
    func updateOutdatedSkills() async {
        await agentService.updateOutdatedSkills()
        refreshAgents()
    }

    func toggleAgent(_ kind: DesktopAgentKind, to enabled: Bool) {
        guard pendingAgentToggles[kind] == nil, !busyAgentActions.contains(kind) else { return }
        pendingAgentToggles[kind] = enabled
        agentActionError = nil
        Task {
            defer { pendingAgentToggles[kind] = nil }
            do {
                // The MCP server runs `trail`: its stable path (the command link) exists before the
                // first registration, so the agent is never given a path that an update would break.
                if enabled { await agentService.ensureCommandLink() }
                let updated = enabled
                    ? try await agentService.connect(kind)
                    : try await agentService.disconnect(kind)
                applyAgentSnapshot(updated)
            } catch is CancellationError {
                DesktopLog.application.debug("Agent integration toggle cancelled agent=\(kind.rawValue, privacy: .private)")
            } catch {
                DesktopLog.application.debug(
                    "Agent integration toggle failed agent=\(kind.rawValue, privacy: .private) enabled=\(enabled, privacy: .public) error=\(error.localizedDescription, privacy: .private)"
                )
                agentActionError = error.localizedDescription
                refreshAgents()
            }
        }
    }

    func updateSkill(for kind: DesktopAgentKind) {
        guard !busyAgentActions.contains(kind), pendingAgentToggles[kind] == nil else { return }
        busyAgentActions.insert(kind)
        agentActionError = nil
        Task {
            defer { busyAgentActions.remove(kind) }
            do {
                let updated = try await agentService.updateSkill(kind)
                applyAgentSnapshot(updated)
            } catch is CancellationError {
                DesktopLog.application.debug("Agent skill update cancelled agent=\(kind.rawValue, privacy: .private)")
            } catch {
                DesktopLog.application.debug(
                    "Agent skill update failed agent=\(kind.rawValue, privacy: .private) error=\(error.localizedDescription, privacy: .private)"
                )
                agentActionError = error.localizedDescription
                refreshAgents()
            }
        }
    }

    func replaceSkill(for kind: DesktopAgentKind) {
        guard !busyAgentActions.contains(kind), pendingAgentToggles[kind] == nil else { return }
        busyAgentActions.insert(kind)
        agentActionError = nil
        Task {
            defer { busyAgentActions.remove(kind) }
            do {
                let updated = try await agentService.replaceSkill(kind)
                applyAgentSnapshot(updated)
            } catch is CancellationError {
                DesktopLog.application.debug("Agent skill replace cancelled agent=\(kind.rawValue, privacy: .private)")
            } catch {
                DesktopLog.application.debug(
                    "Agent skill replace failed agent=\(kind.rawValue, privacy: .private) error=\(error.localizedDescription, privacy: .private)"
                )
                agentActionError = error.localizedDescription
                refreshAgents()
            }
        }
    }

    func repointMCP(for kind: DesktopAgentKind) {
        guard !busyAgentActions.contains(kind), pendingAgentToggles[kind] == nil else { return }
        busyAgentActions.insert(kind)
        agentActionError = nil
        Task {
            defer { busyAgentActions.remove(kind) }
            do {
                let updated = try await agentService.connect(kind)
                applyAgentSnapshot(updated)
            } catch is CancellationError {
                DesktopLog.application.debug("Agent MCP repoint cancelled agent=\(kind.rawValue, privacy: .private)")
            } catch {
                DesktopLog.application.debug(
                    "Agent MCP repoint failed agent=\(kind.rawValue, privacy: .private) error=\(error.localizedDescription, privacy: .private)"
                )
                agentActionError = error.localizedDescription
                refreshAgents()
            }
        }
    }

    /// Follows the daemon's physical-device preferences (push): the current value, then every change.
    /// Followed for the app's life, like the quit settings: the Wi-Fi offer on a device's canvas reads
    /// `turnsOnWirelessWhenPlugged` whether or not Settings was ever open. Idempotent; a stream that
    /// ended (the daemon went away) is subscribed again by the next call.
    func startFollowingPhysicalPreferences() {
        guard physicalPreferencesTask == nil, let service = physicalPreferencesService else { return }
        physicalPreferencesTask = Task { [weak self] in
            let stream = await service.observePhysicalDevicePreferences()
            do {
                for try await preferences in stream {
                    guard let self, !Task.isCancelled else { return }
                    turnsOnWirelessWhenPlugged = preferences.turnOnWirelessWhenPlugged
                }
            } catch is CancellationError {
                DesktopLog.runtime.debug("Physical device preferences observation cancelled")
            } catch {
                DesktopLog.runtime.debug("Physical device preferences observation ended code=\(error: error)")
            }
            // Ended for good: a later activation subscribes again.
            self?.physicalPreferencesTask = nil
        }
    }

    func setWirelessOnPlug(_ enabled: Bool) {
        guard let physicalPreferencesService else { return }
        pendingWirelessOnPlug = enabled
        wirelessOnPlugError = nil
        wirelessOnPlugGeneration &+= 1
        let generation = wirelessOnPlugGeneration
        Task {
            do {
                let updated = try await physicalPreferencesService.setPhysicalDevicePreferences(
                    DesktopPhysicalDevicePreferences(turnOnWirelessWhenPlugged: enabled)
                )
                guard generation == wirelessOnPlugGeneration else { return }
                turnsOnWirelessWhenPlugged = updated.turnOnWirelessWhenPlugged
                pendingWirelessOnPlug = nil
            } catch is CancellationError {
                guard generation == wirelessOnPlugGeneration else { return }
                pendingWirelessOnPlug = nil
                DesktopLog.runtime.debug("Wi-Fi on plug update cancelled")
            } catch {
                DesktopLog.runtime.debug(
                    "Wi-Fi on plug update failed enabled=\(enabled, privacy: .public) code=\(error: error)"
                )
                guard generation == wirelessOnPlugGeneration else { return }
                pendingWirelessOnPlug = nil
                wirelessOnPlugError = "settings.platforms.wireless_on_plug.error"
            }
        }
    }

    // MARK: Terminal (the `trail` command link)

    /// Links this Trail as the command (`replacingAnotherTrail` takes another Trail's place). The
    /// result arrives by the `commandLink` topic like any change from outside; no re-read here.
    func installCommandLink(replacingAnotherTrail: Bool = false) {
        changeCommandLink { service in
            try await service.installCommandLink(replacingAnotherTrail: replacingAnotherTrail)
        }
    }

    func removeCommandLink() {
        changeCommandLink { service in
            try await service.removeCommandLink()
        }
    }

    private func changeCommandLink(
        _ change: @escaping @Sendable (any DesktopCommandLinkServicing) async throws -> Void
    ) {
        guard let commandLinkService, !commandLinkBusy else { return }
        commandLinkBusy = true
        agentActionError = nil
        Task {
            defer { commandLinkBusy = false }
            do {
                try await change(commandLinkService)
            } catch is CancellationError {
                DesktopLog.application.debug("Command link change cancelled")
            } catch {
                DesktopLog.application.debug("Command link change failed error=\(String(describing: error), privacy: .private)")
                agentActionError = String(describing: error)
            }
        }
    }

    private func startObservingCommandLink() {
        guard commandLinkObservationTask == nil, let commandLinkService else { return }
        commandLinkPathHint = commandLinkService.commandLinkPathHint()
        commandLinkObservationTask = Task { [weak self] in
            let observations = await commandLinkService.observeCommandLink()
            do {
                for try await observed in observations {
                    guard let self, !Task.isCancelled else { return }
                    if case let .value(link) = observed { self.commandLink = link }
                }
            } catch is CancellationError {
                DesktopLog.application.debug("Command link observation cancelled")
            } catch {
                DesktopLog.application.debug("Command link observation ended code=\(error: error)")
            }
        }
    }

    func clearAgentError() {
        agentActionError = nil
    }

    private func startObservingAgents() {
        guard agentObservationTask == nil else { return }
        let service = agentService
        agentObservationTask = Task { [weak self] in
            for await _ in service.observeChanges() {
                guard let self, !Task.isCancelled else { break }
                self.refreshAgents()
            }
        }
    }

    private func applyAgentSnapshot(_ snapshot: DesktopAgentIntegrationSnapshot) {
        if let index = agentSnapshots.firstIndex(where: { $0.agent == snapshot.agent }) {
            agentSnapshots[index] = snapshot
        } else {
            agentSnapshots.append(snapshot)
        }
    }
}
