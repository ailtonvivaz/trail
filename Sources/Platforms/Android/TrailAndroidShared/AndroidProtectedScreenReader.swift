import Foundation
import TrailRuntime

/// Reads which screen the guest keeps out of capture (`FLAG_SECURE`) from one `adb shell` round
/// trip, so the Desktop can poll it while a mirror is live.
///
/// Measured on API 36: `dumpsys window windows` lists every window top-most first
/// (`Window #0` is on top), each block carrying `package=`, the `fl=` flags (`SECURE` when the
/// window is protected) and `isVisible=`. The lock screen's credential entry (the bouncer) is the
/// systemui `NotificationShade` window turning `SECURE` (the clock lock screen is not secure and
/// shows in the mirror); the fingerprint sheet is the systemui `BiometricPrompt` window, and
/// `dumpsys fingerprint` names the app that asked for it (`Current operation: {… owner=<pkg> …}`).
/// The credential type comes from `dumpsys lock_settings` and is read only while the bouncer is
/// up; nothing else of the lock settings leaves the guest.
///
/// The keyguard "Swipe up to continue" is the normal state after a fold or a screen-off (measured
/// on the Pixel Fold emulator): `dumpsys window` says `isKeyguardShowing=true` and the
/// `NotificationShade` window is visible WITHOUT `FLAG_SECURE`. The credential type does NOT say
/// whether one will be asked (Android's fold grace period lets a swipe continue even with a PIN
/// set); `dumpsys trust` `deviceLocked=` does. Keyguard up + device not locked is reported as a
/// `lockScreen` with the `swipe` credential (a swipe continues, nothing is typed). Keyguard up +
/// device locked + shade not secure yet (the clock screen of a secured device) stays unreported,
/// as before: its capture shows the screen and the credential is not asked yet.
package enum AndroidProtectedScreenReader {
    static let lockMarker = "@@trail-protected-screen:lock"
    static let biometricMarker = "@@trail-protected-screen:biometric"
    static let keyboardMarker = "@@trail-protected-screen:keyboard"
    /// Printed inside the lock section when the guest says the keyguard is showing.
    static let keyguardToken = "@@trail-keyguard-showing"
    /// Prefix of the `dumpsys trust` line of the current user (`deviceLocked=0|1`).
    static let deviceLockedKey = "deviceLocked="

    /// The guest-side script: the window list filtered to the lines the parser needs (block
    /// boundaries, display, package, flags, visibility), then the credential type only while the
    /// shade is secure and the fingerprint client only while the prompt window exists.
    package static let shellScript = [
        "w=$(dumpsys window windows | grep -E "
            + "'^  [^ ]|^    mDisplayId=|package=|^      fl=|^    isVisible=');",
        "echo \"$w\";",
        "k=$(dumpsys window | grep -m 1 -E 'isKeyguardShowing=true|mKeyguardShowing=true');",
        "if echo \"$w\" | sed -n '/ u0 NotificationShade}:/,/^  [^ ]/p' | grep -q ' SECURE'"
            + " || echo \"$w\" | grep -qE '/[^ ]*\\.(ConfirmLock|ConfirmDeviceCredential)[^ ]*}:'"
            + " || [ -n \"$k\" ]; then",
        "echo '\(lockMarker)'; [ -n \"$k\" ] && echo '\(keyguardToken)';",
        "dumpsys lock_settings | grep -m 1 'CredentialType:';",
        "if [ -n \"$k\" ]; then t=$(dumpsys trust | grep '\(deviceLockedKey)');",
        "echo \"$t\" | grep -m 1 '(current)' || echo \"$t\" | head -n 1; fi;",
        "fi;",
        "case \"$w\" in *' u0 BiometricPrompt}:'*)",
        "echo '\(biometricMarker)'; dumpsys fingerprint | grep -m 1 'Current operation:';;",
        "esac;",
        // The keyboard only matters over a secure window, so it is read only then.
        "if echo \"$w\" | grep -qE '^      fl=(.* )?SECURE( |$)'; then",
        "echo '\(keyboardMarker)'; dumpsys input_method | grep -m 1 'mInputShown=';",
        "fi",
    ].joined(separator: " ")

    /// One window of `dumpsys window windows`.
    struct Window: Equatable {
        let index: Int
        let name: String
        let packageName: String?
        let flags: Set<String>
        let isVisible: Bool

        var isSecure: Bool { flags.contains("SECURE") }
    }

    /// The top-most visible secure window, classified; nil when no visible window is secure.
    ///
    /// `lockedKeyguardOutOfCapture`: the capture is the device's own (`screencap`, scrcpy), where a
    /// locked device's keyguard is black even with no window flagged `SECURE` (a physical device).
    /// The Emulator's host composition shows that keyguard, so it reports only the bouncer there.
    package static func protectedScreen(
        from output: String,
        lockedKeyguardOutOfCapture: Bool = false
    ) -> ProtectedScreen? {
        var output = output[...]
        var keyboardShown = false
        if let range = output.range(of: keyboardMarker) {
            keyboardShown = output[range.upperBound...].contains("mInputShown=true")
            output = output[..<range.lowerBound]
        }
        guard let screen = protectedScreen(
            withoutKeyboard: String(output),
            lockedKeyguardOutOfCapture: lockedKeyguardOutOfCapture
        ) else { return nil }
        return ProtectedScreen(
            kind: screen.kind,
            credential: screen.credential,
            packageName: screen.packageName,
            keyboardShown: keyboardShown
        )
    }

    private static func protectedScreen(
        withoutKeyboard output: String,
        lockedKeyguardOutOfCapture: Bool
    ) -> ProtectedScreen? {
        let sections = split(output)
        let allWindows = windows(in: sections.windows)
        let candidates = allWindows
            .filter { $0.isVisible && $0.isSecure }
            .sorted { $0.index < $1.index }
        guard let top = candidates.first else {
            return keyguardWithoutSecureFlag(
                sections: sections,
                windows: allWindows,
                lockedKeyguardOutOfCapture: lockedKeyguardOutOfCapture
            )
        }
        switch top.name {
        case "NotificationShade":
            return ProtectedScreen(kind: .lockScreen, credential: sections.lock.flatMap(credential))
        case "BiometricPrompt":
            return ProtectedScreen(
                kind: .biometricPrompt,
                packageName: sections.biometric.flatMap(biometricOwner)
            )
        default:
            if isCredentialConfirmation(windowName: top.name) {
                return ProtectedScreen(
                    kind: .credentialConfirmation,
                    credential: sections.lock.flatMap(credential)
                )
            }
            return ProtectedScreen(kind: .application, packageName: top.packageName ?? packageName(ofWindow: top.name))
        }
    }

    /// The keyguard up with no window flagged `SECURE`: the visible shade. Over a device that is not
    /// locked it is the swipe lock screen. Over a locked one, where the capture is the device's own,
    /// it is the credential's lock screen when that credential is a pattern (or unknown): the window
    /// manager keeps that keyguard out of capture without the flag (`WindowState.isSecureLocked`;
    /// measured on a moto g54, Android 15, pattern lock: black in `screencap` on the clock and on the
    /// bouncer alike). Nil when the guest did not say the
    /// keyguard shows, the shade is not visible, or the trust service did not say whether the
    /// device is locked.
    private static func keyguardWithoutSecureFlag(
        sections: (windows: Substring, lock: Substring?, biometric: Substring?),
        windows: [Window],
        lockedKeyguardOutOfCapture: Bool
    ) -> ProtectedScreen? {
        guard let lock = sections.lock,
              lock.contains(keyguardToken),
              windows.contains(where: { $0.name == "NotificationShade" && $0.isVisible }),
              let locked = deviceLocked(lock)
        else { return nil }
        guard locked else { return ProtectedScreen(kind: .lockScreen, credential: .swipe) }
        guard lockedKeyguardOutOfCapture else { return nil }
        // With a PIN or password the same device shows its clock lock screen in every capture and
        // flags the shade `SECURE` once the entry is up (moto g54, Android 15: `screencap`,
        // the stream and the screenshot all show the clock). Only the entry is hidden, and that one
        // is read above from the flag.
        switch credential(lock) {
        case .pin, .password: return nil
        case let other: return ProtectedScreen(kind: .lockScreen, credential: other)
        }
    }

    /// The window blocks of the dump, in dump order. A block starts at `  Window #N Window{…}:`
    /// and ends at the next line indented by two spaces only, so later sections that repeat a
    /// window (`Hiding System Alert Windows:`) never count as a second one.
    static func windows(in text: Substring) -> [Window] {
        var result: [Window] = []
        var current: (index: Int, name: String)?
        var packageName: String?
        var flags: Set<String> = []
        var isVisible = false

        func finish() {
            if let current {
                result.append(Window(
                    index: current.index,
                    name: current.name,
                    packageName: packageName,
                    flags: flags,
                    isVisible: isVisible
                ))
            }
            current = nil
            packageName = nil
            flags = []
            isVisible = false
        }

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.hasSuffix("\r") ? rawLine.dropLast() : rawLine
            if isSectionLine(line) {
                finish()
                current = header(line)
                continue
            }
            guard current != nil else { continue }
            let trimmed = line.drop { $0 == " " }
            if trimmed.hasPrefix("fl="), flags.isEmpty {
                flags = Set(trimmed.dropFirst(3).split(separator: " ").map(String.init))
            } else if trimmed.hasPrefix("isVisible=") {
                isVisible = trimmed.dropFirst("isVisible=".count).hasPrefix("true")
            } else if packageName == nil, let value = field("package=", in: trimmed) {
                packageName = value
            }
        }
        finish()
        return result
    }

    /// Android's own "confirm your credential" screens: Settings' `ConfirmLockPassword`,
    /// `ConfirmLockPattern` (and their `$InternalActivity`), and `ConfirmDeviceCredentialActivity`
    /// that apps open through KeyguardManager. AOSP class names, stable on the Emulator's images.
    static func isCredentialConfirmation(windowName name: String) -> Bool {
        guard let slash = name.firstIndex(of: "/") else { return false }
        let className = name[name.index(after: slash)...].split(separator: ".").last ?? ""
        return className.hasPrefix("ConfirmLock") || className.hasPrefix("ConfirmDeviceCredential")
    }

    /// `... deviceLocked=1` (or `true`) of `dumpsys trust`; nil when the line is missing.
    static func deviceLocked(_ text: Substring) -> Bool? {
        for line in text.split(separator: "\n") {
            guard let range = line.range(of: deviceLockedKey) else { continue }
            let value = line[range.upperBound...].prefix { $0.isLetter || $0.isNumber }.lowercased()
            switch value {
            case "1", "true": return true
            case "0", "false": return false
            default: return nil
            }
        }
        return nil
    }

    /// `CredentialType: PIN` (also `Password`, `Pattern`).
    static func credential(_ text: Substring) -> ProtectedScreen.Credential? {
        for line in text.split(separator: "\n") {
            guard let range = line.range(of: "CredentialType:") else { continue }
            let value = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch value {
            case "pin": return .pin
            case "password": return .password
            case "pattern": return .pattern
            default: return nil
            }
        }
        return nil
    }

    /// The `owner=` of `Current operation: {… owner=com.example, …}`; nil when no client.
    static func biometricOwner(_ text: Substring) -> String? {
        for line in text.split(separator: "\n") where line.contains("Current operation:") {
            guard let value = field("owner=", in: line[...]) else { return nil }
            return value
        }
        return nil
    }

    // MARK: - Lines

    private static func split(_ output: String) -> (windows: Substring, lock: Substring?, biometric: Substring?) {
        var windows = output[...]
        var lock: Substring?
        var biometric: Substring?
        if let range = output.range(of: biometricMarker) {
            biometric = output[range.upperBound...]
            windows = output[..<range.lowerBound]
        }
        if let range = windows.range(of: lockMarker) {
            lock = windows[range.upperBound...]
            windows = windows[..<range.lowerBound]
        }
        return (windows, lock, biometric)
    }

    /// Two-space indented lines open a top-level entry of the dump (a window or another section).
    private static func isSectionLine(_ line: Substring) -> Bool {
        line.hasPrefix("  ") && !line.hasPrefix("   ")
    }

    /// `  Window #7 Window{b46a29e u0 com.trail.sample/com.trail.sample.MainActivity}:`
    private static func header(_ line: Substring) -> (index: Int, name: String)? {
        let trimmed = line.drop { $0 == " " }
        guard trimmed.hasPrefix("Window #") else { return nil }
        let afterHash = trimmed.dropFirst("Window #".count)
        let digits = afterHash.prefix { $0.isNumber }
        guard let index = Int(digits),
              let open = afterHash.firstIndex(of: "{"),
              let close = afterHash.lastIndex(of: "}"),
              open < close
        else { return nil }
        // `{<hash> u<user> <name>}`: the name may itself contain spaces (window titles).
        let inside = afterHash[afterHash.index(after: open)..<close].split(separator: " ", maxSplits: 2)
        guard inside.count == 3 else { return nil }
        return (index, String(inside[2]))
    }

    /// The value after `key` up to the next space or comma.
    private static func field(_ key: String, in line: Substring) -> String? {
        guard let range = line.range(of: key) else { return nil }
        let value = line[range.upperBound...].prefix { $0 != " " && $0 != "," && $0 != "}" }
        return value.isEmpty ? nil : String(value)
    }

    /// `com.example/com.example.Activity` → `com.example`; nil for system window names.
    private static func packageName(ofWindow name: String) -> String? {
        guard let slash = name.firstIndex(of: "/") else { return nil }
        let package = name[..<slash]
        return package.isEmpty ? nil : String(package)
    }
}
