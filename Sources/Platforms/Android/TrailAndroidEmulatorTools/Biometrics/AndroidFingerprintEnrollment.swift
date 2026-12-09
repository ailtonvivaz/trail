import Foundation
import TrailAndroidShared
import TrailAndroidToolsShared
import TrailRuntime
import TrailTools

/// Enrolls and removes the Emulator's fingerprint the only way Android allows: enrolling drives
/// Settings' own screens (screen lock, intro, sensor touches), and removing clears the screen lock,
/// which deletes every enrolled fingerprint, then sets the same PIN back.
///
/// Measured on API 36 (Google APIs): `FINGERPRINT_ENROLL` asks for the PIN, shows the
/// "Set up Pixel Imprint" intro (MORE until I AGREE), then "Touch the sensor"; two touches of a
/// finger that is not enrolled yet finish it. A finger already enrolled ends in "Can't complete
/// fingerprint setup". The screens are FLAG_SECURE, but the Runner reads them through
/// accessibility, so they are driven through the Session like any other input.
extension AndroidEmulatorToolsProvider {
    /// Enrolling walks Settings screen by screen (reading the Runner's tree between taps), so it
    /// is not one ordered mutation: an observation inside one would read as stale.
    package var setsEnrollmentThroughSessionInput: Bool { true }

    /// The PIN Trail creates when the device has no screen lock (fingerprints need one). A lock
    /// that verifies as this PIN is used as is; a lock with any other credential stops enrollment
    /// (Trail does not know it and never replaces it).
    static let enrollmentPIN = "1111"

    func enrollFingerprint(context: ToolSessionContext) async throws -> Bool {
        let operation = "set-enrollment"
        if try await fingerprintEnrollmentCount(operation: operation, context: context) > 0 {
            return true
        }
        let instance = try await requireInstance(for: context)
        let pin = try await enrollmentPIN(serial: instance.serial, operation: operation, context: context)
        // Over the keyguard the Settings screens stay behind it (and the Runner cannot read them).
        try await unlock(with: pin, serial: instance.serial, context: context)
        // A fresh task every time: the task an earlier enrollment left behind (Home was pressed on
        // its last screen) would only be brought to the front, empty, and no screen would open
        // ("Activity not started, its current task has been brought to the front").
        try await shell(
            serial: instance.serial,
            "am start --activity-clear-task -a android.settings.FINGERPRINT_ENROLL",
            operation,
            context
        )

        try await waitForActivity(
            serial: instance.serial,
            containing: "ConfirmLock",
            operation: operation,
            context: context
        )
        try await shell(serial: instance.serial, Self.inputText(pin), operation, context)
        try await shell(serial: instance.serial, "input keyevent KEYCODE_ENTER", operation, context)

        // However the flow ends, the Settings task goes away and the task below it (the app the
        // user had open) comes back to the front as it was, not the launcher.
        do {
            try await acceptEnrollmentIntro(serial: instance.serial, context: context)
            try await touchSensorUntilEnrolled(serial: instance.serial, context: context)
        } catch {
            await closeEnrollmentTask(serial: instance.serial, context: context)
            throw error
        }
        await closeEnrollmentTask(serial: instance.serial, context: context)
        return try await fingerprintEnrollmentCount(operation: operation, context: context) > 0
    }

    func removeFingerprints(context: ToolSessionContext) async throws -> Bool {
        let operation = "set-enrollment"
        if try await fingerprintEnrollmentCount(operation: operation, context: context) == 0 {
            return false
        }
        let instance = try await requireInstance(for: context)
        guard try await lockCredentialIs(Self.enrollmentPIN, serial: instance.serial, context: context) else {
            throw unknownLockCredential(operation: operation, context: context)
        }
        // Removing the credential deletes every fingerprint; the same PIN goes back right after.
        let secret = Self.shellQuoted(Self.enrollmentPIN)
        try await shell(serial: instance.serial, "locksettings clear --old \(secret)", operation, context)
        try await shell(serial: instance.serial, "locksettings set-pin \(secret)", operation, context)
        return try await fingerprintEnrollmentCount(operation: operation, context: context) > 0
    }

    /// The intro footer's primary button: among the enabled buttons' frames, the right-most one
    /// on the lowest row.
    /// The intro's primary button among the Runner's nodes. The Runner names a node's role after
    /// its Android class (`android.widget.Button` is `Button`), Compose buttons included.
    static func enrollmentPrimaryButtonFrame(
        in nodes: [(role: String?, enabled: Bool?, frame: ScreenRect?)]
    ) -> ScreenRect? {
        enrollmentPrimaryButtonFrame(amongButtons: nodes.compactMap { node in
            guard node.role == "Button", node.enabled != false else { return nil }
            return node.frame
        })
    }

    static func enrollmentPrimaryButtonFrame(amongButtons buttons: [ScreenRect]) -> ScreenRect? {
        guard let lowest = buttons.map(\.y).max() else { return nil }
        // One row: buttons whose top sits within a few points of the lowest one.
        return buttons
            .filter { abs($0.y - lowest) < 8 }
            .max { $0.x < $1.x }
    }

    /// The root task holding Settings' fingerprint enrollment, from `am stack list` (each
    /// `RootTask id=` line followed by its tasks).
    static func enrollmentRootTaskID(inStackList output: String) -> Int? {
        var rootTask: Int?
        for line in output.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("RootTask id=") {
                rootTask = Int(text.dropFirst("RootTask id=".count).prefix { $0.isNumber })
            } else if text.hasPrefix("taskId="),
                      text.contains(Self.settingsPackage + "/"),
                      text.localizedCaseInsensitiveContains("fingerprint") {
                return rootTask
            }
        }
        return nil
    }

    /// Removes the enrollment's Settings task so the task under it comes back as it was. Best
    /// effort: a task that is already gone, or a removal that fails, leaves the screen to the user.
    private func closeEnrollmentTask(serial: String, context: ToolSessionContext) async {
        do {
            let list = try await shell(serial: serial, "am stack list", "set-enrollment", context)
            guard let rootTask = Self.enrollmentRootTaskID(inStackList: list) else {
                AndroidEnvironmentToolsLog.native.debug(
                    "android_fingerprint_enroll_task_absent",
                    ["device": .public(context.deviceID)]
                )
                return
            }
            try await shell(serial: serial, "cmd activity stack remove \(rootTask)", "set-enrollment", context)
        } catch {
            AndroidEnvironmentToolsLog.native.debug(
                "android_fingerprint_enroll_task_close_failed",
                [
                    "device": .public(context.deviceID),
                    "error.type": .type(of: error),
                ]
            )
        }
    }

    // MARK: - Steps

    /// A fingerprint needs a secure screen lock. With none, Trail sets its PIN; with Trail's PIN it
    /// goes on; any other credential stops here. Returns the PIN enrollment confirms with.
    private func enrollmentPIN(
        serial: String,
        operation: String,
        context: ToolSessionContext
    ) async throws -> String {
        if try await lockCredentialIs(nil, serial: serial, context: context) {
            try await shell(serial: serial, "locksettings set-pin \(Self.enrollmentPIN)", operation, context)
            AndroidEnvironmentToolsLog.native.debug(
                "android_fingerprint_enroll_set_pin",
                ["device": .public(context.deviceID)]
            )
            return Self.enrollmentPIN
        }
        guard try await lockCredentialIs(Self.enrollmentPIN, serial: serial, context: context) else {
            throw unknownLockCredential(operation: operation, context: context)
        }
        return Self.enrollmentPIN
    }

    private func unlock(
        with pin: String,
        serial: String,
        context: ToolSessionContext
    ) async throws {
        try await shell(serial: serial, "input keyevent KEYCODE_WAKEUP", "set-enrollment", context)
        guard try await keyguardShowing(serial: serial, context: context) else { return }
        try await shell(serial: serial, "wm dismiss-keyguard", "set-enrollment", context)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        try await shell(serial: serial, Self.inputText(pin), "set-enrollment", context)
        try await shell(serial: serial, "input keyevent KEYCODE_ENTER", "set-enrollment", context)
        for _ in 0 ..< 20 {
            try await Task.sleep(nanoseconds: 250_000_000)
            if try await !keyguardShowing(serial: serial, context: context) { return }
        }
        throw enrollmentStuck(step: "unlock", context: context)
    }

    /// `input text` for any credential: shell-quoted, spaces as `%s` (how `input` reads them).
    static func inputText(_ secret: String) -> String {
        "input text " + shellQuoted(secret.replacingOccurrences(of: " ", with: "%s"))
    }

    /// One argument for the device shell: as is when only letters and digits (a PIN), otherwise
    /// single-quoted with inner quotes closed and escaped.
    static func shellQuoted(_ value: String) -> String {
        AndroidShell.quoteUnlessPlain(value)
    }

    private func keyguardShowing(serial: String, context: ToolSessionContext) async throws -> Bool {
        try await shell(
            serial: serial,
            "dumpsys activity activities | grep -m1 isKeyguardShowing; true",
            "set-enrollment",
            context
        ).contains("isKeyguardShowing=true")
    }

    /// Whether the screen lock credential is `pin` (`nil`: no secure lock at all).
    private func lockCredentialIs(_ secret: String?, serial: String, context: ToolSessionContext) async throws -> Bool {
        let command = secret.map { "locksettings verify --old \(Self.shellQuoted($0))" } ?? "locksettings verify"
        let output = try await shell(
            serial: serial,
            "\(command) 2>&1; true",
            "set-enrollment",
            context
        )
        return output.contains("verified successfully")
    }

    /// Taps the intro's primary footer button (MORE, then I AGREE) until Settings reaches the
    /// sensor screen. The intro is Compose without resource ids, and its labels follow the device
    /// language, so the button is found by place, not text: the footer's right-most button is the
    /// primary one, "No thanks" sits on its left (measured on API 36). The tree comes
    /// straight from the Runner's accessibility (the screens are FLAG_SECURE, so no screenshot),
    /// and the tap is `input tap` at the button's centre: the Session's foreground tracking may
    /// still be on the keyguard Trail just dismissed.
    private func acceptEnrollmentIntro(serial: String, context: ToolSessionContext) async throws {
        for _ in 0 ..< 12 {
            let top = try await topActivity(serial: serial, context: context)
            if top.contains("FindSensor") || top.contains("EnrollEnrolling") { return }
            if top.contains("FingerprintEnroll") {
                let tree = try await context.access.withPlatformConnection(
                    as: (any AndroidRunnerAccessibilityToolsConnection).self
                ) { connection in
                    try await connection.captureAccessibilityTree(
                        maximumNodeCount: AccessibilityLimits.maximumNodeCount,
                        maximumDepth: AccessibilityLimits.maximumDepth
                    )
                }
                if let frame = Self.enrollmentPrimaryButtonFrame(
                    in: tree.nodes.map { ($0.role, $0.enabled, $0.frameInScreenPoints) }
                ) {
                    let scale = tree.geometry.scale
                    let x = Int(((frame.x + frame.width / 2) * scale).rounded())
                    let y = Int(((frame.y + frame.height / 2) * scale).rounded())
                    try await shell(serial: serial, "input tap \(x) \(y)", "set-enrollment", context)
                } else {
                    AndroidEnvironmentToolsLog.native.debug(
                        "android_fingerprint_enroll_intro_button_absent",
                        ["nodes": .public(tree.nodes.count)]
                    )
                }
            }
            try await Task.sleep(nanoseconds: 700_000_000)
        }
        throw enrollmentStuck(step: "intro", context: context)
    }

    /// Touches and lifts the matching finger until Settings finishes or the count goes up.
    private func touchSensorUntilEnrolled(serial: String, context: ToolSessionContext) async throws {
        let finger = String(Self.matchingFingerID)
        for _ in 0 ..< 30 {
            _ = try await runEnvironmentADB(
                ["-s", serial, "emu", "finger", "touch", finger],
                operation: "set-enrollment",
                context: context,
                outputLimitBytes: 64 * 1024
            )
            try await Task.sleep(nanoseconds: 500_000_000)
            _ = try await runEnvironmentADB(
                ["-s", serial, "emu", "finger", "remove", finger],
                operation: "set-enrollment",
                context: context,
                outputLimitBytes: 64 * 1024
            )
            try await Task.sleep(nanoseconds: 500_000_000)
            if try await fingerprintEnrollmentCount(operation: "set-enrollment", context: context) > 0 {
                return
            }
            let top = try await topActivity(serial: serial, context: context)
            if top.contains("EnrollFinish") { return }
            if !top.contains("FindSensor"), !top.contains("EnrollEnrolling") {
                throw enrollmentStuck(step: "sensor", context: context)
            }
        }
        throw enrollmentStuck(step: "sensor", context: context)
    }

    private func waitForActivity(
        serial: String,
        containing name: String,
        operation: String,
        context: ToolSessionContext
    ) async throws {
        for _ in 0 ..< 20 {
            if try await topActivity(serial: serial, context: context).contains(name) { return }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw enrollmentStuck(step: "screen-lock", context: context)
    }

    private func topActivity(serial: String, context: ToolSessionContext) async throws -> String {
        let output = try await shell(
            serial: serial,
            "dumpsys activity activities | grep -m1 -E \"topResumedActivity|ResumedActivity:\"; true",
            "set-enrollment",
            context
        )
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func fingerprintEnrollmentCount(operation: String, context: ToolSessionContext) async throws -> Int {
        let instance = try await requireInstance(for: context)
        let result = try await runEnvironmentADB(
            ["-s", instance.serial, "shell", "dumpsys", "fingerprint"],
            operation: operation,
            context: context,
            outputLimitBytes: 1024 * 1024
        )
        return try AndroidFingerprintDump(result.standardOutput).enrolledCount
    }

    @discardableResult
    private func shell(
        serial: String,
        _ command: String,
        _ operation: String,
        _ context: ToolSessionContext
    ) async throws -> String {
        try await runEnvironmentADB(
            ["-s", serial, "shell", command],
            operation: operation,
            context: context,
            outputLimitBytes: 1024 * 1024
        ).standardOutput
    }

    private static let settingsPackage = "com.android.settings"

    private func unknownLockCredential(operation: String, context: ToolSessionContext) -> TrailError {
        TrailError(
            code: .targetNotActionable,
            message: "The emulator's screen lock uses a credential Trail does not know. Remove the "
                + "lock in Settings (Security, Screen lock), and try again.",
            details: [
                .init(key: "operation", value: operation),
                .init(key: "reason", value: "unknown_screen_lock"),
                .init(key: "deviceId", value: context.deviceID.rawValue),
            ]
        )
    }

    private func enrollmentStuck(step: String, context: ToolSessionContext) -> TrailError {
        TrailError(
            code: .actionOutcomeUnknown,
            message: "Fingerprint enrollment stopped at the \(step) step in Settings. This device's "
                + "Settings may differ from the ones Trail knows (API 36); enroll a fingerprint in the "
                + "Android Settings (Security, Fingerprint) instead.",
            retryable: true,
            details: [
                .init(key: "operation", value: "set-enrollment"),
                .init(key: "reason", value: "fingerprint_enrollment_stuck"),
                .init(key: "step", value: step),
                .init(key: "deviceId", value: context.deviceID.rawValue),
            ]
        )
    }
}
