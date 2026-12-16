import TrailAndroidShared
import TrailRuntime

extension AndroidDeviceSessionConnection: KeyboardDismissingInput {
    package func dismissKeyboard() async throws -> Bool {
        guard try await keyboardIsShown() else { return false }
        _ = try await performInput(AndroidKeyboardDismissal.backRequest())
        return true
    }

    private func keyboardIsShown() async throws -> Bool {
        try Task.checkCancellation()
        try admitOperation()
        defer { finishOperation() }
        return try await reportingDisconnection {
            let result = try await commandExecutor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial, "shell", AndroidKeyboardDismissal.shellScript],
                    outputLimitBytes: 8 * 1_024
                ),
                timeoutNanoseconds: min(operationTimeoutNanoseconds, 5_000_000_000)
            )
            guard result.termination.succeeded else {
                AndroidLog.input.debug(
                    "android_device_keyboard_read_failed serial=\(serial, privacy: .private) termination=\(String(describing: result.termination), privacy: .private)"
                )
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The Android device did not say over adb whether its keyboard is up.",
                    retryable: true,
                    details: [.init(key: "operation", value: "android-keyboard-state")]
                )
            }
            return AndroidKeyboardDismissal.isShown(shellOutput: result.standardOutput)
        }
    }
}
