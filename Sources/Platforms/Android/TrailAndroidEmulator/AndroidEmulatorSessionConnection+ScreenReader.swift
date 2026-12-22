import Foundation
import TrailAndroidShared
import TrailRuntime

extension AndroidEmulatorSessionConnection: ScreenReaderStateConnection, AndroidScreenReaderConnection,
    AndroidRunnerScreenReaderConnection, RuntimeShutdownPreparingConnection
{
    func prepareForRuntimeShutdown() async {
        guard let (deviceID, files) = talkBackRestoreTarget else { return }
        await restoreTalkBack(.runtimeShutdown, deviceID: deviceID, files: files)
    }

    func screenReaderState() async throws -> ScreenReaderState? {
        try await observeTalkBack().state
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
            shellOutput: await shell(
                AndroidTalkBackSettings.readScriptWithSpeechVolume, operation: "android-talkback-settings"
            ),
            includesSpeechVolume: true
        )
    }

    package func prepareTalkBack(_ variant: AndroidTalkBackVariant) async throws {
        _ = try await shell(
            "pm grant \(variant.packageName) android.permission.POST_NOTIFICATIONS 2>/dev/null; true",
            operation: "android-talkback-grant"
        )
    }

    package func applyTalkBackSettings(_ settings: AndroidTalkBackSettings) async throws {
        defer {
            forgetTalkBackObservation()
            // Turning TalkBack on or off is when another build or an update shows up.
            talkBackVersions.removeAll()
        }
        _ = try await shell(settings.writeScript, operation: "android-talkback-apply")
        await talkBackKeyboard.unplug()
        // Ready for the first shortcut, which would otherwise wait for it.
        if settings.enablesTalkBack, !isClosing, takesKeyboardCommands() { await talkBackKeyboard.prepare() }
    }

    /// An Emulator without a hardware keyboard gets none plugged: TalkBack would ignore it.
    private func takesKeyboardCommands() -> Bool {
        do {
            return try emulatorInput?().hasHardwareKeyboard ?? true
        } catch {
            AndroidLog.device.debug("Emulator input unread before plugging the TalkBack keyboard", ["error": .error(error)])
            return false
        }
    }

    package func talkBackVersionName(_ variant: AndroidTalkBackVariant) async throws -> String? {
        if let known = talkBackVersions[variant.packageName] { return known }
        let output = try await shell(
            AndroidTalkBackKeymap.versionScript(packageName: variant.packageName),
            operation: "android-talkback-version"
        )
        let version = AndroidTalkBackKeymap.versionName(shellOutput: output)
        talkBackVersions[variant.packageName] = version
        return version
    }

    package func speechRateSetting() async throws -> Int {
        AndroidSpeechRateSetting.rate(
            shellOutput: try await shell(AndroidSpeechRateSetting.readScript, operation: "android-speech-rate")
        )
    }

    package func setSpeechRateSetting(_ rate: Int) async throws {
        _ = try await shell(AndroidSpeechRateSetting.writeScript(rate), operation: "android-speech-rate-set")
    }

    package func sendTalkBackShortcut(_ shortcut: AndroidTalkBackShortcut) async throws {
        // TalkBack takes its commands only from a hardware keyboard: without one the chord is lost in silence.
        // Other key input (text, system keys) reaches the app either way and is not checked here.
        if let emulatorInput, try emulatorInput().hasHardwareKeyboard == false {
            throw Self.hardwareKeyboardOff()
        }
        guard shortcut.modifiers.contains("Meta") else {
            try await screenReaderInputDriver().chord(modifiers: shortcut.modifiers, key: shortcut.key)
            return
        }
        // The emulator's qwerty2 layout omits Meta. Sending that chord through its keyboard
        // can deliver a bare arrow or space to the app.
        try admitOperation()
        defer { finishOperation() }
        try await talkBackKeyboard.send(shortcut)
    }

    static func hardwareKeyboardOff() -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "The Android Emulator runs without a hardware keyboard (hw.keyboard=no in the AVD's "
                + "configuration), so TalkBack ignores the keyboard commands Trail sends.",
            details: [
                .init(key: "reason", value: "emulator_hardware_keyboard_off"),
                .init(
                    key: "remediation",
                    value: "Set hw.keyboard=yes in the AVD's config.ini, then stop and start the device."
                ),
            ]
        )
    }

    package func talkBackMoveCursor(to point: NormalizedPoint) async throws -> AndroidTalkBackCursorMove {
        // The Emulator's own input passes TalkBack's touch exploration: a finger is what a person does.
        try await screenReaderInputDriver().perform(.tap(point: point))
        return .finger
    }

    package func sendSystemBack() async throws {
        try await screenReaderInputDriver().perform(.back(bestEffort: false))
    }

    package func talkBackTwoFingerSwipe(from: NormalizedPoint, to: NormalizedPoint) async throws {
        try await screenReaderInputDriver().twoFingerSwipe(from: from, to: to, nanoseconds: 300_000_000)
    }
}
