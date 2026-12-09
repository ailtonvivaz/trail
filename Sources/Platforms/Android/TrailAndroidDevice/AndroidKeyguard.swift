import TrailRuntime

/// The lock screen of a physical Android device, read in one `adb shell` round trip.
///
/// Measured on the moto g54 (Android 15):
/// the lock screen up is `isKeyguardShowing=true` in `dumpsys window`, and `dumpsys trust` says
/// `deviceLocked=1` while a credential is still needed; the screen off is `mWakefulness=Dozing`
/// or `Asleep` in `dumpsys power`. Credential-encrypted storage stays available after the first
/// unlock, so `sys.user.0.ce_available` (what the emulator uses) does not see this lock.
package struct AndroidKeyguardObservation: Sendable, Hashable {
    package let keyguardShowing: Bool
    /// `deviceLocked=` of the current user; nil when the guest did not say.
    package let deviceLocked: Bool?
    /// False while the screen is off; nil when the guest did not say.
    package let screenOn: Bool?

    package init(keyguardShowing: Bool, deviceLocked: Bool?, screenOn: Bool?) {
        self.keyguardShowing = keyguardShowing
        self.deviceLocked = deviceLocked
        self.screenOn = screenOn
    }

    /// The lock screen covers the device (with or without a credential to enter): the user has
    /// to get past it, and Trail never does that on its own.
    package var lockState: DeviceLockState { keyguardShowing ? .locked : .unlocked }

    /// The system window that covers the app while the lock screen is up.
    package static let keyguardOwner = "com.android.systemui"

    static let screenMarker = "@@trail-keyguard:power"

    package static let shellScript = [
        "dumpsys window 2>/dev/null | grep -m 1 -E 'isKeyguardShowing=|mKeyguardShowing=';",
        "t=$(dumpsys trust 2>/dev/null | grep 'deviceLocked=');",
        "echo \"$t\" | grep -m 1 '(current)' || echo \"$t\" | head -n 1;",
        "echo '\(screenMarker)';",
        "dumpsys power 2>/dev/null | grep -m 1 'mWakefulness='",
    ].joined(separator: " ")

    /// Nil when the output does not carry the keyguard line (a guest that answered something
    /// else): the caller keeps what it knew.
    package static func parse(_ output: String) -> AndroidKeyguardObservation? {
        let parts = output.components(separatedBy: screenMarker)
        let lockPart = parts.first ?? ""
        let powerPart = parts.count > 1 ? parts[1] : ""
        guard let keyguardShowing = flag(in: lockPart, keys: ["isKeyguardShowing=", "mKeyguardShowing="])
        else { return nil }
        let deviceLocked = value(in: lockPart, key: "deviceLocked=").flatMap { token -> Bool? in
            switch token {
            case "1", "true": true
            case "0", "false": false
            default: nil
            }
        }
        let screenOn = value(in: powerPart, key: "mWakefulness=").map { $0 == "Awake" }
        return AndroidKeyguardObservation(
            keyguardShowing: keyguardShowing,
            deviceLocked: deviceLocked,
            screenOn: screenOn
        )
    }

    private static func flag(in text: String, keys: [String]) -> Bool? {
        for key in keys {
            if let token = value(in: text, key: key) { return token == "true" }
        }
        return nil
    }

    /// The token right after `key`, up to the next space, comma or bracket.
    private static func value(in text: String, key: String) -> String? {
        guard let range = text.range(of: key) else { return nil }
        let rest = text[range.upperBound...]
        let token = rest.prefix { !$0.isWhitespace && $0 != "," && $0 != ")" && $0 != "]" }
        return token.isEmpty ? nil : String(token)
    }
}
