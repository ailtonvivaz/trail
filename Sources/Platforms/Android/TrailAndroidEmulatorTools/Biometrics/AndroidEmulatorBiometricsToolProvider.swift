import Foundation
import TrailRuntime
import TrailAndroidToolsShared
import TrailTools

/// Fingerprint on the Android Emulator: its sensor HAL (`ranchu`) takes a finger from the console
/// (its gRPC `sendFingerprint`), and `dumpsys fingerprint` tells the enrollment, the running
/// authentication and how many touches it accepted or rejected, so every response is read back.
///
/// Enrolling drives Settings' own screens and removing clears the screen lock
/// (`AndroidFingerprintEnrollment.swift`).
extension AndroidEmulatorToolsProvider: BiometricsToolProvider {
    /// The finger Trail touches for a match: Android Studio's Extended Controls default, the one
    /// a fingerprint enrolled through Studio or `adb emu finger touch 1` carries.
    static let matchingFingerID = 1
    /// A finger no one enrolls by default, touched for a non-match.
    static let nonMatchingFingerID = 10

    package func detectBiometricPrompt(
        for context: ToolSessionContext,
    ) async throws -> BiometricPromptProviderPayload {
        let dump = try await fingerprintDump(operation: "detect-prompt", context: context)
        // Settings enrolling (the user by hand, or Trail's own walk) waits for touches of the
        // finger being enrolled: the system service says so, whatever the screen shows.
        if dump.enrolling {
            return BiometricPromptProviderPayload(active: true, modality: .fingerprint, purpose: .enrollment)
        }
        // The lock screen listens for a finger too (owner com.android.systemui): that is the
        // device's own unlock, not an app asking, so it is no prompt to answer for an app.
        let appPrompt = dump.authenticating && !dump.authenticatingForLockScreen
        // The modality names the waiting prompt's sensor, so no prompt reads as none.
        return BiometricPromptProviderPayload(
            active: appPrompt,
            modality: appPrompt ? .fingerprint : .none
        )
    }

    package func biometricEnrollment(for context: ToolSessionContext) async throws -> Bool {
        try await fingerprintDump(operation: "get-enrollment", context: context).enrolledCount > 0
    }

    package func biometricSensor(for context: ToolSessionContext) async -> BiometricModality? {
        do {
            let dump = try await fingerprintDump(operation: "sensor", context: context)
            return dump.hasSensor ? .fingerprint : BiometricModality.none
        } catch {
            AndroidEnvironmentToolsLog.native.debug(
                "android_biometric_sensor_unavailable",
                ["error.type": .type(of: error)]
            )
            return nil
        }
    }

    package func setBiometricEnrollment(
        _ enrolled: Bool,
        for context: ToolSessionContext,
    ) async throws -> Bool {
        try validate(context)
        return enrolled
            ? try await enrollFingerprint(context: context)
            : try await removeFingerprints(context: context)
    }

    package func respondToBiometricPrompt(
        _ outcome: BiometricMatchOutcome,
        for context: ToolSessionContext,
    ) async throws {
        let operation = outcome.rawValue
        let before = try await fingerprintDump(operation: operation, context: context)
        guard before.hasSensor else {
            throw environmentUnsupportedError(
                capability: .biometrics,
                operation: operation,
                context: context,
                message: "This Android Emulator has no fingerprint sensor.",
            )
        }
        if before.enrolling {
            try await touchEnrollingSensor(outcome, enrolledCount: before.enrolledCount, context: context)
            return
        }
        guard before.authenticating else {
            throw TrailError(
                code: .targetNotFound,
                message: "No biometric prompt is waiting for a finger.",
                details: [.init(key: "operation", value: operation)]
            )
        }
        if outcome == .match, before.enrolledCount == 0 {
            throw environmentUnsupportedError(
                capability: .biometrics,
                operation: operation,
                context: context,
                message: "No fingerprint is enrolled. " + Self.enrollmentGuidance,
            )
        }

        let finger = outcome == .match ? Self.matchingFingerID : Self.nonMatchingFingerID
        let control = try emulatorLocator.control(for: context)
        // A touch inside the HAL's back-off after a failure reads as a timed lockout, which
        // SystemUI turns into "Too many attempts" and the PIN bouncer.
        let wait = await fingerprintPacer.delayBeforeTouch(on: context.deviceID)
        if wait > .zero {
            AndroidEnvironmentToolsLog.native.debug(
                "android_biometric_touch_paced",
                ["wait": .public(wait)]
            )
            try await Task.sleep(for: wait)
        }
        try await control.sendFingerprint(fingerID: finger, touching: true)
        // The HAL keeps the finger down until it is lifted: read the result, lift, then report.
        let readBack: Result<Void, any Error>
        do {
            try await awaitFingerprintResult(outcome, finger: finger, since: before, context: context)
            readBack = .success(())
        } catch {
            readBack = .failure(error)
        }
        do {
            try await control.sendFingerprint(fingerID: finger, touching: false)
        } catch {
            AndroidEnvironmentToolsLog.native.debug(
                "android_biometric_finger_lift_failed",
                ["error.type": .type(of: error)]
            )
        }
        try readBack.get()
    }

    /// The finger an enrollment touches: the next one after those already enrolled (Trail
    /// enrolls from finger 1 up), so a second enrollment never repeats one — Settings refuses a
    /// finger already enrolled ("Can't complete fingerprint setup"). Finger 1
    /// stays the matching one; the non-matching finger is never enrolled. The HAL reports only
    /// how many are enrolled, not which.
    static func enrollmentFingerID(enrolledCount: Int) -> Int? {
        let finger = matchingFingerID + enrolledCount
        return finger < nonMatchingFingerID ? finger : nil
    }

    /// One touch of the finger being enrolled: down, held as the Emulator's `ranchu` HAL takes
    /// an enrollment step, lifted. Settings counts the steps; there is no match or failure.
    private func touchEnrollingSensor(
        _ outcome: BiometricMatchOutcome,
        enrolledCount: Int,
        context: ToolSessionContext,
    ) async throws {
        guard outcome == .match else {
            throw TrailError(
                code: .invalidArgument,
                message: "Settings is enrolling a fingerprint: touch the sensor (match); a non-match does not apply.",
                details: [.init(key: "operation", value: outcome.rawValue)]
            )
        }
        guard let fingerID = Self.enrollmentFingerID(enrolledCount: enrolledCount) else {
            throw TrailError(
                code: .targetNotActionable,
                message: "Every finger Trail can touch is already enrolled; remove fingerprints in Settings first.",
                details: [.init(key: "operation", value: outcome.rawValue)]
            )
        }
        let control = try emulatorLocator.control(for: context)
        try await control.sendFingerprint(fingerID: fingerID, touching: true)
        try await Task.sleep(for: .milliseconds(500))
        try await control.sendFingerprint(fingerID: fingerID, touching: false)
    }

    private func awaitFingerprintResult(
        _ outcome: BiometricMatchOutcome,
        finger: Int,
        since before: AndroidFingerprintDump,
        context: ToolSessionContext,
    ) async throws {
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 100_000_000)
            let after = try await fingerprintDump(operation: outcome.rawValue, context: context)
            if after.acceptCount > before.acceptCount {
                await fingerprintPacer.recordSuccess(on: context.deviceID)
                guard outcome == .match else {
                    throw TrailError(
                        code: .targetNotActionable,
                        message: "Finger \(finger) is enrolled, so it matched instead of failing.",
                        details: [.init(key: "finger", value: String(finger))]
                    )
                }
                return
            }
            if after.rejectCount > before.rejectCount {
                await fingerprintPacer.recordFailure(on: context.deviceID)
                guard outcome == .nonMatch else {
                    throw TrailError(
                        code: .targetNotActionable,
                        message: "The prompt rejected finger \(finger): the enrolled fingerprint is another finger. "
                            + Self.enrollmentGuidance,
                        details: [.init(key: "finger", value: String(finger))]
                    )
                }
                return
            }
        }
        throw TrailError(
            code: .actionOutcomeUnknown,
            message: "The fingerprint touch was sent, but the prompt reported no result.",
            details: [.init(key: "finger", value: String(finger))]
        )
    }

    private static let enrollmentGuidance =
        "Enroll a fingerprint in the emulator's Settings (Security, Fingerprint), touching the sensor "
            + "with finger \(matchingFingerID) (`adb emu finger touch \(matchingFingerID)`, or Android Studio's default)."

    private func fingerprintDump(
        operation: String,
        context: ToolSessionContext,
    ) async throws -> AndroidFingerprintDump {
        try validate(context)
        let instance = try await requireInstance(for: context)
        let result = try await runEnvironmentADB(
            ["-s", instance.serial, "shell", "dumpsys", "fingerprint"],
            operation: operation,
            context: context,
            outputLimitBytes: 1024 * 1024,
        )
        return try AndroidFingerprintDump(result.standardOutput)
    }
}

/// What `dumpsys fingerprint` reports: one JSON line of per-sensor counters and the operation the
/// service runs now (`FingerprintAuthenticationClient` while a prompt or the lock screen waits).
struct AndroidFingerprintDump: Equatable {
    let hasSensor: Bool
    let enrolledCount: Int
    let acceptCount: Int
    let rejectCount: Int
    let authenticating: Bool
    /// The running authentication is the lock screen's own (`owner=com.android.systemui`).
    let authenticatingForLockScreen: Bool
    /// Settings is enrolling a fingerprint and the sensor waits for the finger
    /// (`Current operation: {… FingerprintEnrollClient, … owner=com.android.settings …}`).
    let enrolling: Bool

    private struct Counters: Decodable {
        struct Print: Decodable {
            let count: Int
            let accept: Int
            let reject: Int
        }

        let prints: [Print]
    }

    init(_ output: String) throws {
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        guard let json = lines.first(where: { $0.hasPrefix("{") && $0.contains("\"prints\"") }) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The Android fingerprint service report has no counters."
            )
        }
        let counters: Counters
        do {
            counters = try JSONDecoder().decode(Counters.self, from: Data(json.utf8))
        } catch {
            throw TrailError(
                code: .protocolMismatch,
                message: "The Android fingerprint service counters are unreadable.",
                details: [.init(key: "cause", value: String(describing: error))]
            )
        }
        hasSensor = !counters.prints.isEmpty
        enrolledCount = counters.prints.reduce(0) { $0 + $1.count }
        acceptCount = counters.prints.reduce(0) { $0 + $1.accept }
        rejectCount = counters.prints.reduce(0) { $0 + $1.reject }
        let operation = lines.first {
            $0.hasPrefix("Current operation:") && $0.contains("AuthenticationClient")
        }
        authenticating = operation != nil
        authenticatingForLockScreen = operation?.contains("owner=com.android.systemui,") == true
        enrolling = lines.contains { $0.hasPrefix("Current operation:") && $0.contains("EnrollClient") }
    }
}

/// Paces fingerprint touches the way the Emulator's `ranchu` HAL expects
/// (`device/generic/goldfish/hals/fingerprint/storage.cpp`): after a failed attempt the next one
/// counts only after 500 ms (1-2 failures in a row), 3 s (3-4) or 10 s (5-9); a touch earlier is a
/// timed lockout. The failure streak ends with a match, or when it expires (10 s, 1 min, 10 min).
/// Measured: non-match then match 450 ms apart → `onLockoutTimed(50 ms)` and the bouncer.
actor AndroidFingerprintPacer {
    private struct Streak {
        var failures: Int
        var lastFailure: ContinuousClock.Instant
    }

    private var streaks: [DeviceID: Streak] = [:]
    private let clock = ContinuousClock()

    func delayBeforeTouch(on device: DeviceID) -> Duration {
        guard let streak = streaks[device] else { return .zero }
        let now = clock.now
        guard now < streak.lastFailure + Self.expiration(after: streak.failures) else {
            streaks[device] = nil
            return .zero
        }
        let ready = streak.lastFailure + Self.backoff(after: streak.failures) + .milliseconds(100)
        return now < ready ? ready - now : .zero
    }

    func recordFailure(on device: DeviceID) {
        let now = clock.now
        if var streak = streaks[device], now < streak.lastFailure + Self.expiration(after: streak.failures) {
            streak.failures += 1
            streak.lastFailure = now
            streaks[device] = streak
        } else {
            streaks[device] = Streak(failures: 1, lastFailure: now)
        }
    }

    func recordSuccess(on device: DeviceID) {
        streaks[device] = nil
    }

    static func backoff(after failures: Int) -> Duration {
        switch failures {
        case ..<3: .milliseconds(500)
        case 3 ..< 5: .seconds(3)
        default: .seconds(10)
        }
    }

    static func expiration(after failures: Int) -> Duration {
        switch failures {
        case ..<3: .seconds(10)
        case 3 ..< 5: .seconds(60)
        default: .seconds(600)
        }
    }
}
