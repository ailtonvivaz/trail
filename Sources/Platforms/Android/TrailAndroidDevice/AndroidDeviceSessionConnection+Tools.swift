import Foundation
import TrailAndroidShared
import TrailRuntime

/// Tool-facing Runner bridges, TalkBack screen-reader surface, and push change signals for a
/// physical Android Session generation.
extension AndroidDeviceSessionConnection:
    AndroidToolsTargetConnection,
    AndroidRunnerAccessibilityToolsConnection,
    AndroidRunnerClipboardToolsConnection,
    AndroidRunnerRegionalToolsConnection,
    AndroidRunnerScreenReaderConnection,
    ScreenReaderStateConnection,
    AndroidScreenReaderConnection,
    RuntimeShutdownPreparingConnection,
    RuntimePermissionChangeObserving,
    ApplicationInventoryChangeObserving,
    RegionalSettingsChangeObserving,
    SystemSettingsChangeObserving,
    DeviceLocationChangeObserving,
    DeviceScreenReaderSpeechChangeObserving
{
    // MARK: Tools Target

    package func androidToolsTarget() async throws -> AndroidRunningInstance {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        if await routeLost() {
            throw TrailError.deviceDisconnected(deviceID: deviceID)
        }
        return AndroidRunningInstance(deviceID: deviceID, serial: serial, bootIdentity: bootIdentity)
    }

    package func confirmAndroidToolsTarget(_ expected: AndroidRunningInstance) async throws {
        try Task.checkCancellation()
        guard !isSessionClosing else {
            throw TrailError(
                code: .sessionStale,
                message: "The Android device Session is shutting down.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        if await routeLost() {
            throw TrailError.deviceDisconnected(deviceID: deviceID)
        }
        let current = AndroidRunningInstance(deviceID: deviceID, serial: serial, bootIdentity: bootIdentity)
        guard current == expected else {
            throw TrailError(
                code: .deviceChanged,
                message: "The Android device instance changed during the Tool operation.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "expectedSerial", value: expected.serial),
                    .init(key: "actualSerial", value: current.serial),
                ]
            )
        }
    }

    // MARK: Runner Accessibility Tools

    package func supportsAccessibilityTools() async throws -> Bool {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await reportingDisconnection {
            guard let connection = try self.runnerIfReady(),
                  let toolsConnection = connection as? any AndroidRunnerAccessibilityToolsConnection
            else {
                return false
            }
            return try await toolsConnection.supportsAccessibilityTools()
        }
    }

    package func captureAccessibilityTree(
        maximumNodeCount: Int,
        maximumDepth: Int
    ) async throws -> AndroidRunnerAccessibilitySnapshot {
        try await admitted(requiringUnlocked: "accessibility") {
            guard let toolsConnection = try await self.runner(for: "accessibility")
                as? any AndroidRunnerAccessibilityToolsConnection
            else {
                throw self.runnerToolCapabilityUnavailable("accessibility")
            }
            return try await self.synchronizationGate.withObservation {
                try await toolsConnection.captureAccessibilityTree(
                    maximumNodeCount: maximumNodeCount,
                    maximumDepth: maximumDepth
                )
            }
        }
    }

    package func hitTestAccessibility(
        at point: NormalizedPoint,
        maximumNodeCount: Int,
        maximumDepth: Int
    ) async throws -> AndroidRunnerAccessibilityHitTest {
        try await admitted(requiringUnlocked: "accessibility") {
            guard let toolsConnection = try await self.runner(for: "accessibility")
                as? any AndroidRunnerAccessibilityToolsConnection
            else {
                throw self.runnerToolCapabilityUnavailable("accessibility")
            }
            return try await self.synchronizationGate.withObservation {
                try await toolsConnection.hitTestAccessibility(
                    at: point,
                    maximumNodeCount: maximumNodeCount,
                    maximumDepth: maximumDepth
                )
            }
        }
    }

    // MARK: Runner Clipboard Tools

    package func supportsClipboardTools() async throws -> Bool {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await reportingDisconnection {
            guard let connection = try self.runnerIfReady(),
                  let toolsConnection = connection as? any AndroidRunnerClipboardToolsConnection
            else {
                return false
            }
            return try await toolsConnection.supportsClipboardTools()
        }
    }

    package func supportsClipboardWrite() async throws -> Bool {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await reportingDisconnection {
            guard let connection = try self.runnerIfReady(),
                  let toolsConnection = connection as? any AndroidRunnerClipboardToolsConnection
            else {
                return false
            }
            return try await toolsConnection.supportsClipboardWrite()
        }
    }

    package func readClipboard() async throws -> String {
        try await admitted {
            guard let toolsConnection = try await self.runner(for: "clipboard")
                as? any AndroidRunnerClipboardToolsConnection
            else {
                throw self.runnerToolCapabilityUnavailable("clipboard")
            }
            return try await toolsConnection.readClipboard()
        }
    }

    @discardableResult
    package func writeClipboard(_ text: String) async throws -> Int {
        try await admitted {
            guard let toolsConnection = try await self.runner(for: "clipboard")
                as? any AndroidRunnerClipboardToolsConnection
            else {
                throw self.runnerToolCapabilityUnavailable("clipboard")
            }
            return try await toolsConnection.writeClipboard(text)
        }
    }

    // MARK: Runner Regional Tools

    package func supportsRegionalTools() async throws -> Bool {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await reportingDisconnection {
            guard let connection = try self.runnerIfReady(),
                  let toolsConnection = connection as? any AndroidRunnerRegionalToolsConnection
            else {
                return false
            }
            return try await toolsConnection.supportsRegionalTools()
        }
    }

    package func readLocales() async throws -> [String] {
        try await admitted {
            guard let toolsConnection = try await self.runner(for: "regional")
                as? any AndroidRunnerRegionalToolsConnection
            else {
                throw self.runnerToolCapabilityUnavailable("regional")
            }
            return try await toolsConnection.readLocales()
        }
    }

    package func readSupportedRegional() async throws -> AndroidRunnerRegionalSupported {
        try await admitted {
            guard let toolsConnection = try await self.runner(for: "regional")
                as? any AndroidRunnerRegionalToolsConnection
            else {
                throw self.runnerToolCapabilityUnavailable("regional")
            }
            return try await toolsConnection.readSupportedRegional()
        }
    }

    package func writeLocales(_ languages: [String]) async throws -> [String] {
        try await admitted {
            guard let toolsConnection = try await self.runner(for: "regional")
                as? any AndroidRunnerRegionalToolsConnection
            else {
                throw self.runnerToolCapabilityUnavailable("regional")
            }
            return try await toolsConnection.writeLocales(languages)
        }
    }

    // MARK: Screen Reader (TalkBack)

    func attachTalkBackRestore(deviceID: DeviceID, files: AndroidTalkBackRestoreFiles) async {
        talkBackRestore = (deviceID, files)
        await restoreTalkBack(.acquisition, deviceID: deviceID, files: files)
    }

    func prepareForRuntimeShutdown() async {
        guard let (deviceID, files) = talkBackRestore else { return }
        await restoreTalkBack(.runtimeShutdown, deviceID: deviceID, files: files)
    }

    private func restoreTalkBack(
        _ moment: AndroidTalkBackRestoreMoment,
        deviceID: DeviceID,
        files: AndroidTalkBackRestoreFiles
    ) async {
        do {
            guard let record = try files.load(deviceID), moment.applies(to: record) else { return }
            let result = try await commandExecutor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial, "shell", record.settings.writeScript],
                    outputLimitBytes: 16 * 1_024
                ),
                timeoutNanoseconds: 10_000_000_000
            )
            guard result.termination.succeeded else {
                AndroidLog.screenReader.debug(
                    "TalkBack restore failed device=\(deviceID, privacy: .id) termination=\(String(describing: result.termination), privacy: .private)"
                )
                return
            }
            forgetTalkBackObservation()
            try files.remove(deviceID)
        } catch {
            AndroidLog.screenReader.debug(
                "TalkBack restore failed device=\(deviceID, privacy: .id) error=\(error: error)"
            )
        }
    }

    func screenReaderState() async throws -> ScreenReaderState? {
        try await observeTalkBack().state
    }

    package func screenReaderEvents(since: UInt64?) async throws -> AndroidRunnerScreenReaderEvents {
        try await admitted {
            guard let connection = try await self.runner(for: "screenReader") as? any AndroidRunnerScreenReaderConnection else {
                throw self.runnerToolCapabilityUnavailable("screenReader")
            }
            return try await connection.screenReaderEvents(since: since)
        }
    }

    package func talkBackObservationNow() async throws -> AndroidTalkBackObservation {
        forgetTalkBackObservation()
        return try await observeTalkBack()
    }

    package func talkBackObservationForCommand() async throws -> AndroidTalkBackObservation {
        let recent = try await observeTalkBack()
        return recent.enabled ? recent : try await talkBackObservationNow()
    }

    package func talkBackSettings() async throws -> AndroidTalkBackSettings {
        try AndroidTalkBackSettings(
            shellOutput: await runScreenReaderShell(AndroidTalkBackSettings.readScript, operation: "android-talkback-settings")
        )
    }

    package func prepareTalkBack(_ variant: AndroidTalkBackVariant) async throws {
        _ = try await runScreenReaderShell(
            "pm grant \(variant.packageName) android.permission.POST_NOTIFICATIONS 2>/dev/null; true",
            operation: "android-talkback-grant"
        )
        // The reader's shortcuts type on Trail's keyboard. Plugged now, while TalkBack is still
        // off: Android announces a new keyboard ("Configure physical keyboard"), and TalkBack would
        // read that into the first command's receipt (Galaxy S20 FE, One UI 5.1). Best effort: the
        // first shortcut plugs it otherwise.
        do {
            try await admitted {
                try await self.scrcpyInputDriver().plugKeyboard(keyboards: self.scrcpyKeyboards)
            }
        } catch {
            AndroidLog.screenReader.debug(
                "android_device_keyboard_before_talkback_failed serial=\(self.serial, privacy: .private) error=\(error: error)"
            )
        }
    }

    package func applyTalkBackSettings(_ settings: AndroidTalkBackSettings) async throws {
        defer {
            forgetTalkBackObservation()
            // Turning TalkBack on or off is when another build or an update shows up.
            talkBackVersions.removeAll()
        }
        _ = try await runScreenReaderShell(settings.writeScript, operation: "android-talkback-apply")
    }

    package func talkBackVersionName(_ variant: AndroidTalkBackVariant) async throws -> String? {
        if let known = talkBackVersions[variant.packageName] { return known }
        let output = try await runScreenReaderShell(
            AndroidTalkBackKeymap.versionScript(packageName: variant.packageName),
            operation: "android-talkback-version"
        )
        let version = AndroidTalkBackKeymap.versionName(shellOutput: output)
        talkBackVersions[variant.packageName] = version
        return version
    }

    package func speechRateSetting() async throws -> Int {
        AndroidSpeechRateSetting.rate(
            shellOutput: try await runScreenReaderShell(AndroidSpeechRateSetting.readScript, operation: "android-speech-rate")
        )
    }

    package func setSpeechRateSetting(_ rate: Int) async throws {
        _ = try await runScreenReaderShell(AndroidSpeechRateSetting.writeScript(rate), operation: "android-speech-rate-set")
    }

    package func sendTalkBackShortcut(_ shortcut: AndroidTalkBackShortcut) async throws {
        try await admitted {
            try await self.scrcpyInputDriver().sendTalkBackShortcut(shortcut, keyboards: self.scrcpyKeyboards)
        }
    }

    package func talkBackMoveCursor(to point: NormalizedPoint) async throws -> AndroidTalkBackCursorMove {
        // The Runner sets the accessibility focus itself: no touch for TalkBack to interpret.
        .accessibilityFocus(focused: try await focusScreenReader(at: point))
    }

    package func focusScreenReader(at point: NormalizedPoint) async throws -> Bool {
        try await admitted {
            guard let connection = try await self.runner(for: "screenReader") as? any AndroidRunnerScreenReaderConnection else {
                throw self.runnerToolCapabilityUnavailable("screenReader")
            }
            return try await connection.focusScreenReader(at: point)
        }
    }

    package func sendSystemBack() async throws {
        try await admitted {
            try await self.scrcpyInputDriver().perform(.back(bestEffort: false))
        }
    }

    package func talkBackTwoFingerSwipe(from: NormalizedPoint, to: NormalizedPoint) async throws {
        try await admitted {
            try await self.scrcpyInputDriver().twoFingerSwipe(from: from, to: to, nanoseconds: 300_000_000)
        }
    }

    func screenReaderTouchRequest(
        for request: PlatformInputActionRequest
    ) async throws -> AndroidScreenReaderTouchRouting.Plan? {
        try await AndroidScreenReaderTouchRouting.plan(
            for: request,
            exploresTouch: { await self.screenReaderExploresTouch() },
            viewport: { try await self.currentGeometry().viewportInScreenPoints }
        )
    }

    func screenReaderExploresTouch() async -> Bool {
        do {
            return try await observeTalkBack().exploresTouch
        } catch {
            AndroidLog.screenReader.debug("android_device_screen_reader_state_failed serial=\(serial, privacy: .private) error=\(error: error)")
            return false
        }
    }

    func observeTalkBack() async throws -> AndroidTalkBackObservation {
        if let talkBackObservation,
           talkBackSettingsWatchActive
               || clock.now() &- talkBackObservation.readAt < Self.screenReaderStateLifetimeNanoseconds
        {
            return talkBackObservation.observation
        }
        let result = try await commandExecutor.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial, "shell", AndroidTalkBackObservation.shellScript],
                outputLimitBytes: 8 * 1_024
            ),
            timeoutNanoseconds: 3_000_000_000
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android device did not answer the screen reader read over adb.",
                retryable: true,
                details: [.init(key: "operation", value: "android-talkback-state")]
            )
        }
        let observation = AndroidTalkBackObservation(shellOutput: result.standardOutput)
        talkBackObservation = (observation, clock.now())
        return observation
    }

    func forgetTalkBackObservation() {
        talkBackObservation = nil
    }

    private func runScreenReaderShell(_ script: String, operation: String) async throws -> String {
        try await admitted {
            let result = try await self.commandExecutor.run(
                AndroidCommand(
                    executable: self.adbPath,
                    arguments: ["-s", self.serial, "shell", script],
                    outputLimitBytes: 64 * 1_024
                ),
                timeoutNanoseconds: 10_000_000_000
            )
            guard result.termination.succeeded else {
                AndroidLog.screenReader.debug(
                    "android_device_screen_reader_shell_failed serial=\(self.serial, privacy: .private) operation=\(operation, privacy: .private) termination=\(String(describing: result.termination), privacy: .private)"
                )
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The Android device did not answer over adb.",
                    retryable: true,
                    details: [.init(key: "operation", value: operation)]
                )
            }
            return result.standardOutput
        }
    }

    // MARK: Runner Push Change Signals

    func runtimePermissionChanges() async throws -> AsyncStream<Void> {
        try await runnerPushes(.permissionsChanged, capability: "permission changes")
    }

    func applicationInventoryChanges() async throws -> AsyncStream<Void> {
        try await runnerPushes(.packagesChanged, capability: "application changes")
    }

    func regionalSettingsChanges() async throws -> AsyncStream<Void> {
        try await runnerPushes(.regionalChanged, capability: "regional changes")
    }

    func systemSettingsChanges() async throws -> AsyncStream<Void> {
        try await runnerPushes(.settingsChanged, capability: "settings changes")
    }

    func deviceLocationChanges() async throws -> AsyncStream<Void> {
        try await runnerPushesOrReady(.locationChanged, capability: "location changes")
    }

    func screenReaderSpeechChanges() async throws -> AsyncStream<Void> {
        try await runnerPushesOrReady(.screenReaderChanged, capability: "screen reader speech")
    }

    private func runnerPushes(_ push: AndroidRunnerPush, capability: String) async throws -> AsyncStream<Void> {
        try Task.checkCancellation()
        guard let connection = try runner(for: capability) as? any AndroidRunnerPushConnection else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Android Runner does not signal \(capability)."
            )
        }
        return try await connection.pushes(push)
    }

    private func runnerPushesOrReady(_ push: AndroidRunnerPush, capability: String) async throws -> AsyncStream<Void> {
        try Task.checkCancellation()
        guard !isSessionClosing else {
            throw TrailError(
                code: .sessionStale,
                message: "The Android device Session is shutting down.",
                retryable: true
            )
        }
        if runnerIsReady {
            return try await runnerPushes(push, capability: capability)
        }
        return runnerReadySignal()
    }

    nonisolated func runnerToolCapabilityUnavailable(_ capability: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "The Android Runner does not implement the requested Session tool capability.",
            details: [.init(key: "capability", value: capability)]
        )
    }
}
