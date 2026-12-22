import Foundation
import TrailRuntime

/// A TalkBack build Trail knows, by its package and accessibility service. The list is explicit
/// (no matching by name): Google's TalkBack ships in `google_apis`/Play images and on most
/// phones; Samsung's One UI ships its own build under another package.
package struct AndroidTalkBackVariant: Sendable, Hashable {
    package let id: ScreenReaderVariant
    package let packageName: String
    /// The flattened component written to `enabled_accessibility_services`.
    package let serviceComponent: String

    package static let google = AndroidTalkBackVariant(
        id: .google,
        packageName: "com.google.android.marvin.talkback",
        serviceComponent: "com.google.android.marvin.talkback/com.google.android.marvin.talkback.TalkBackService"
    )
    package static let samsung = AndroidTalkBackVariant(
        id: .samsung,
        packageName: "com.samsung.android.accessibility.talkback",
        serviceComponent: "com.samsung.android.accessibility.talkback/com.samsung.android.marvin.talkback.TalkBackService"
    )

    /// Every known build, in the order Trail picks one to turn on: the device maker's own build
    /// first, because it is what the device's users hear.
    package static let known: [AndroidTalkBackVariant] = [.samsung, .google]

    /// The known build whose service this component names (full or short form).
    package static func owning(component: String) -> AndroidTalkBackVariant? {
        known.first { component.hasPrefix($0.packageName + "/") }
    }
}

/// TalkBack as the guest reports it, from one shell round trip.
package struct AndroidTalkBackObservation: Sendable, Hashable {
    /// The known builds the device has, in `AndroidTalkBackVariant.known` order. An image without
    /// any (AOSP) has none.
    package let installedVariants: [AndroidTalkBackVariant]
    /// The build whose service is in `enabled_accessibility_services` with accessibility on.
    package let enabledVariant: AndroidTalkBackVariant?
    /// TalkBack explores by touch: a finger focuses, a double tap activates.
    package let exploresTouch: Bool

    package init(
        installedVariants: [AndroidTalkBackVariant],
        enabledVariant: AndroidTalkBackVariant?,
        exploresTouch: Bool
    ) {
        self.installedVariants = installedVariants
        self.enabledVariant = enabledVariant
        self.exploresTouch = exploresTouch
    }

    package var installed: Bool { !installedVariants.isEmpty }
    package var enabled: Bool { enabledVariant != nil }

    /// The build that is on or, while off, the one turning TalkBack on uses: what the device
    /// already has, never one Trail would have to install.
    package var preferredVariant: AndroidTalkBackVariant? {
        enabledVariant ?? installedVariants.first
    }

    /// Settings, then one `installed:<package>` line per known package present and enabled (a
    /// disabled build cannot be turned on). A missing package is not a failure: the script always
    /// ends successfully, so "not installed" never reads as a broken transport.
    package static let shellScript: String = {
        let packages = AndroidTalkBackVariant.known.map(\.packageName).joined(separator: " ")
        return "settings get secure enabled_accessibility_services; "
            + "settings get secure accessibility_enabled; "
            + "settings get secure touch_exploration_enabled; "
            + "for p in \(packages); do "
            + "pm list packages -e \(AndroidDeviceUser.deviceScriptFlag) \"$p\" 2>/dev/null "
            + "| grep -qx \"package:$p\" && echo \"installed:$p\"; "
            + "done; true"
    }()

    package init(shellOutput: String) {
        let lines = shellOutput.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        func line(_ index: Int) -> String { index < lines.count ? lines[index] : "" }
        let services = AndroidTalkBackSettings.services(line(0))
        let accessibilityOn = line(1) == "1"
        enabledVariant = accessibilityOn
            ? services.lazy.compactMap(AndroidTalkBackVariant.owning(component:)).first
            : nil
        exploresTouch = line(2) == "1"
        let present = Set(lines.dropFirst(3).compactMap { line -> String? in
            guard line.hasPrefix("installed:") else { return nil }
            return String(line.dropFirst("installed:".count))
        })
        installedVariants = AndroidTalkBackVariant.known.filter { present.contains($0.packageName) }
    }

    package var state: ScreenReaderState? {
        guard installed || enabled else { return nil }
        return ScreenReaderState(
            enabled: enabled,
            reader: .talkBack,
            variant: preferredVariant?.id,
            installedVariants: installedVariants.map(\.id)
        )
    }
}

/// The device's speech rate: `Settings.Secure.tts_default_rate`, a percentage of the normal rate
/// (100 is normal). TalkBack passes it with every phrase it speaks (probed on API 36, TalkBack 16:
/// 200 here made each request carry rate 200), so writing it changes TalkBack's rate without root.
/// Unset reads as 100. The range is Android's own Text-to-speech slider.
package enum AndroidSpeechRateSetting {
    package static let normal = 100
    package static let minimum = 10
    package static let maximum = 600

    package static let readScript = "settings get secure tts_default_rate"

    package static func writeScript(_ rate: Int) -> String {
        "settings put secure tts_default_rate \(min(max(rate, minimum), maximum))"
    }

    /// `null` or an unreadable value is the normal rate; a value another tool left outside the
    /// slider reads as its nearest end, so the reported value always lies in the reported range.
    package static func rate(shellOutput: String) -> Int {
        let text = shellOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(text), value > 0 else { return normal }
        return min(max(value, minimum), maximum)
    }
}

/// The volume TalkBack speaks at on the device's speaker: `Settings.System.volume_a11y_speaker`, an index
/// from 0 to 15. With nothing stored, Android copies the media volume when TalkBack turns on; a new
/// Emulator has that at 5 of 15, about 31 dB below the voice, and its recorded sound comes after the volume
/// (measured on API 36 and 37). Android reads the setting when TalkBack turns on, so it is written before.
package enum AndroidTalkBackSpeechVolume: Codable, Sendable, Hashable {
    /// What Trail writes to turn TalkBack on: the voice as loud as its engine makes it.
    case full
    /// What the device had before Trail; `nil` = nothing stored.
    case original(String?)

    package static let settingName = "volume_a11y_speaker"
    static let fullIndex = "15"

    /// Putting the original back leaves alone a volume the person chose while TalkBack was on.
    var writeScript: String {
        switch self {
        case .full:
            return "settings put system \(Self.settingName) \(Self.fullIndex)"
        case let .original(value):
            let write = value.map { "settings put system \(Self.settingName) \(AndroidShell.quote($0))" }
                ?? "settings delete system \(Self.settingName) >/dev/null"
            return "if [ \"$(settings get system \(Self.settingName))\" = \(Self.fullIndex) ]; then \(write); fi"
        }
    }
}

/// The guest settings Trail changes to turn TalkBack on, captured before the change so they can
/// be restored exactly. `nil` = the setting did not exist (`null`).
package struct AndroidTalkBackSettings: Codable, Sendable, Hashable {
    package var enabledAccessibilityServices: String?
    package var accessibilityEnabled: String?
    package var defaultSpeechEngine: String?
    /// `nil` = Trail leaves this device's volume alone (a phone, whose volume is its person's).
    package var speechVolume: AndroidTalkBackSpeechVolume?

    package init(
        enabledAccessibilityServices: String?,
        accessibilityEnabled: String?,
        defaultSpeechEngine: String?,
        speechVolume: AndroidTalkBackSpeechVolume? = nil
    ) {
        self.enabledAccessibilityServices = enabledAccessibilityServices
        self.accessibilityEnabled = accessibilityEnabled
        self.defaultSpeechEngine = defaultSpeechEngine
        self.speechVolume = speechVolume
    }

    package static let readScript = "settings get secure enabled_accessibility_services; "
        + "settings get secure accessibility_enabled; "
        + "settings get secure tts_default_synth"
    /// `readScript`, then the speech volume, for a device whose volume Trail manages (an Emulator).
    package static let readScriptWithSpeechVolume = readScript
        + "; settings get system \(AndroidTalkBackSpeechVolume.settingName)"

    /// `includesSpeechVolume`: the output is `readScriptWithSpeechVolume`'s.
    package init(shellOutput: String, includesSpeechVolume: Bool = false) {
        let lines = shellOutput.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        func value(_ index: Int) -> String? {
            guard index < lines.count, !lines[index].isEmpty, lines[index] != "null" else { return nil }
            return lines[index]
        }
        enabledAccessibilityServices = value(0)
        accessibilityEnabled = value(1)
        defaultSpeechEngine = value(2)
        speechVolume = includesSpeechVolume ? .original(value(3)) : nil
    }

    package static let trailSpeechEngine = "app.vivaz.trail.runner"

    static func services(_ raw: String?) -> [String] {
        guard let raw, raw != "null" else { return [] }
        return raw.split(separator: ":").map(String.init).filter { !$0.isEmpty }
    }

    /// These settings as they were before Trail's own Session touched them. The Runner's
    /// UiAutomation is an accessibility client: while it is connected the system keeps
    /// `accessibility_enabled` at 1 and puts it back to 0 when it leaves (measured on a moto g54).
    /// With no accessibility service in the list, that 1 is Trail's own, so the
    /// original is 0; restoring the 1 would leave the flag on with nothing enabled once the Runner
    /// is gone.
    package func withoutTrailClientFlag() -> AndroidTalkBackSettings {
        guard Self.services(enabledAccessibilityServices).isEmpty else { return self }
        var copy = self
        copy.accessibilityEnabled = "0"
        return copy
    }

    /// Whether these settings leave a TalkBack running.
    package var enablesTalkBack: Bool {
        accessibilityEnabled == "1" && Self.services(enabledAccessibilityServices).contains(where: Self.isTalkBack)
    }

    /// Any known TalkBack build's service: only one TalkBack runs at a time.
    static func isTalkBack(_ component: String) -> Bool {
        AndroidTalkBackVariant.owning(component: component) != nil
    }

    /// These settings with `variant`'s TalkBack added to the services the user already had (none
    /// removed; another TalkBack build is replaced, two would speak over each other).
    package func enablingTalkBack(_ variant: AndroidTalkBackVariant) -> AndroidTalkBackSettings {
        var services = Self.services(enabledAccessibilityServices).filter { !Self.isTalkBack($0) }
        services.append(variant.serviceComponent)
        var copy = self
        copy.enabledAccessibilityServices = services.joined(separator: ":")
        copy.accessibilityEnabled = "1"
        // TalkBack hands Trail's engine every phrase whole; the Runner forwards it to the
        // device's own voice so it is still heard.
        copy.defaultSpeechEngine = Self.trailSpeechEngine
        if speechVolume != nil { copy.speechVolume = .full }
        return copy
    }

    /// These settings with every TalkBack build taken out, for a reader Trail did not turn on.
    package func disablingTalkBack() -> AndroidTalkBackSettings {
        let services = Self.services(enabledAccessibilityServices).filter { !Self.isTalkBack($0) }
        var copy = self
        copy.enabledAccessibilityServices = services.isEmpty ? nil : services.joined(separator: ":")
        if services.isEmpty { copy.accessibilityEnabled = "0" }
        copy.speechVolume = nil
        return copy
    }

    /// One shell script that writes every setting (`delete` for a nil one). The full volume goes before
    /// TalkBack turns on, which is when Android reads it; the original goes back after TalkBack is off.
    package var writeScript: String {
        let settings = [
            Self.write("enabled_accessibility_services", enabledAccessibilityServices),
            Self.write("accessibility_enabled", accessibilityEnabled),
            Self.write("tts_default_synth", defaultSpeechEngine),
        ]
        let scripts: [String] = switch speechVolume {
        case nil: settings
        case .full?: [AndroidTalkBackSpeechVolume.full.writeScript] + settings
        case let .original(value)?: settings + [AndroidTalkBackSpeechVolume.original(value).writeScript]
        }
        return scripts.joined(separator: "; ")
    }

    private static func write(_ key: String, _ value: String?) -> String {
        guard let value else { return "settings delete secure \(key) >/dev/null" }
        return "settings put secure \(key) \(AndroidShell.quote(value))"
    }
}

/// TalkBack keyboard shortcuts with the default keymap, sent through the AVD's hardware keyboard
///. Measured on TalkBack 16, API 36: 40–67 ms from key to focus.
package struct AndroidTalkBackShortcut: Sendable, Hashable {
    package let modifiers: [String]
    package let key: String

    package static let next = Self(modifiers: ["Alt"], key: "ArrowRight")
    package static let previous = Self(modifiers: ["Alt"], key: "ArrowLeft")
    package static let first = Self(modifiers: ["Alt", "Control"], key: "ArrowLeft")
    package static let last = Self(modifiers: ["Alt", "Control"], key: "ArrowRight")
    package static let activate = Self(modifiers: ["Alt"], key: "Enter")
    package static let longPress = Self(modifiers: ["Alt", "Shift"], key: "Enter")
    package static let readingControlNext = Self(modifiers: ["Alt", "Shift", "Control"], key: "ArrowDown")
    package static let readingControlPrevious = Self(modifiers: ["Alt", "Shift", "Control"], key: "ArrowUp")
    package static let readingControlItemNext = Self(modifiers: ["Alt"], key: "ArrowDown")
    package static let readingControlItemPrevious = Self(modifiers: ["Alt"], key: "ArrowUp")
    package static let back = Self(modifiers: ["Alt"], key: "Backspace")
    package static let magicTap = Self(modifiers: ["Alt", "Shift"], key: " ")

    // Enhanced keymap (TalkBack 16.2+): the TalkBack key is Search (Meta).
    package static let enhancedNext = Self(modifiers: ["Meta"], key: "ArrowRight")
    package static let enhancedPrevious = Self(modifiers: ["Meta"], key: "ArrowLeft")
    package static let enhancedFirst = Self(modifiers: ["Meta", "Control"], key: "ArrowLeft")
    package static let enhancedLast = Self(modifiers: ["Meta", "Control"], key: "ArrowRight")
    package static let enhancedActivate = Self(modifiers: ["Meta"], key: " ")
    package static let enhancedLongPress = Self(modifiers: ["Meta", "Shift"], key: " ")
    package static let enhancedReadingControlNext = Self(modifiers: ["Meta", "Shift"], key: "ArrowRight")
    package static let enhancedReadingControlPrevious = Self(modifiers: ["Meta", "Shift"], key: "ArrowLeft")
    /// TalkBack 17.1 says it itself: "Action + Up or Down arrow to read by words" (the help page's
    /// tables disagree with each other; measured on a moto g54).
    package static let enhancedReadingControlItemNext = Self(modifiers: ["Meta"], key: "ArrowDown")
    package static let enhancedReadingControlItemPrevious = Self(modifiers: ["Meta"], key: "ArrowUp")
    package static let enhancedMagicTap = Self(modifiers: ["Meta", "Control"], key: "Enter")
}

/// TalkBack's keyboard keymap. The Default keymap uses Alt as the TalkBack key; the Enhanced keymap
/// (TalkBack 16.2 and later turn it on at first activation) uses the keyboard's Action key, Search
/// (Meta) on Android, with other chords for clicks, reading controls and media, and none for Back
/// (support.google.com/accessibility/android/answer/6110948). Measured: TalkBack 16.0 on
/// the Emulator and Samsung's 15.1 answer the Default keymap; Google's 17.1 on a moto g54 answers
/// Search+arrow and ignores Alt+arrow. The keymap is a TalkBack setting Trail cannot read, so it
/// follows the installed version, never a second try (a second chord would act twice).
package enum AndroidTalkBackKeymap: Sendable, Hashable {
    case standard
    case enhanced

    /// `versionName` as `dumpsys package` prints it (`17.1.0.1003738110`); unknown = Default.
    package init(versionName: String?) {
        let parts = (versionName ?? "").split(separator: ".").map { Int($0.prefix { $0.isNumber }) }
        guard parts.count >= 2, let major = parts[0], let minor = parts[1] else {
            self = .standard
            return
        }
        self = (major, minor) >= (16, 2) ? .enhanced : .standard
    }

    /// One shell command printing the `versionName=` line of `packageName`, nothing when absent.
    package static func versionScript(packageName: String) -> String {
        "dumpsys package \(AndroidShell.quote(packageName)) 2>/dev/null | grep -m1 'versionName='; true"
    }

    /// The version in `versionScript`'s output.
    package static func versionName(shellOutput: String) -> String? {
        shellOutput.split(separator: "\n").lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("versionName=") }
            .map { String($0.dropFirst("versionName=".count)) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// How a cursor move reached TalkBack.
package enum AndroidTalkBackCursorMove: Sendable, Hashable {
    /// A finger TalkBack's touch exploration interpreted.
    case finger
    /// Accessibility focus set by the Runner; false when nothing TalkBack focuses is there.
    case accessibilityFocus(focused: Bool)
}

/// The Session's TalkBack surface for the screen reader tool: settings over ADB,
/// shortcuts and gestures through the Emulator's own input, which TalkBack's filter sees.
package protocol AndroidScreenReaderConnection: DeviceSessionConnection {
    /// A fresh read (the cache is dropped first).
    func talkBackObservationNow() async throws -> AndroidTalkBackObservation
    /// On as read moments ago, so quick commands do not each wait for a read; off is always read again.
    func talkBackObservationForCommand() async throws -> AndroidTalkBackObservation
    func talkBackSettings() async throws -> AndroidTalkBackSettings
    /// Grants `variant` its notification permission before it starts: granting it while TalkBack
    /// runs turns TalkBack off (measured on API 36).
    func prepareTalkBack(_ variant: AndroidTalkBackVariant) async throws
    func applyTalkBackSettings(_ settings: AndroidTalkBackSettings) async throws
    /// The installed `versionName` of `variant` (`17.1.0.1003738110`), nil when it is not known.
    func talkBackVersionName(_ variant: AndroidTalkBackVariant) async throws -> String?
    func sendTalkBackShortcut(_ shortcut: AndroidTalkBackShortcut) async throws
    /// `tts_default_rate` (percent; 100 normal).
    func speechRateSetting() async throws -> Int
    func setSpeechRateSetting(_ rate: Int) async throws
    /// Puts TalkBack's cursor on what is under `point`, the way this device can: a finger where
    /// touch exploration sees it (the Emulator's own input), accessibility focus from the Runner
    /// where an injected finger would skip TalkBack and activate the element (a phone).
    func talkBackMoveCursor(to point: NormalizedPoint) async throws -> AndroidTalkBackCursorMove
    func talkBackTwoFingerSwipe(from: NormalizedPoint, to: NormalizedPoint) async throws
    /// The system's Back key, for the reader's escape where its keymap has no chord for it (the
    /// Enhanced keymap); Back is the system's, TalkBack does not need to see it.
    func sendSystemBack() async throws
}

package extension AndroidScreenReaderConnection {
    func talkBackObservationForCommand() async throws -> AndroidTalkBackObservation {
        try await talkBackObservationNow()
    }
}
