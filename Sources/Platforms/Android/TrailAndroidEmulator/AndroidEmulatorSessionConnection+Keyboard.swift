import TrailAndroidShared
import TrailRuntime

extension AndroidEmulatorSessionConnection: KeyboardDismissingInput {
    package func dismissKeyboard() async throws -> Bool {
        let output = try await shell(AndroidKeyboardDismissal.shellScript, operation: "android-keyboard-state")
        guard AndroidKeyboardDismissal.isShown(shellOutput: output) else { return false }
        _ = try await performInput(AndroidKeyboardDismissal.backRequest())
        return true
    }
}
