import Foundation
import Testing
import TrailRuntime
@testable import TrailAndroidShared

/// Google's and Samsung's TalkBack, recognized from the explicit list (a Galaxy ships Samsung's own
/// build; reported on a Galaxy S20 FE, One UI 5.1).
@Suite("Android TalkBack variants")
struct AndroidTalkBackVariantTests {
    private static let googleService = AndroidTalkBackVariant.google.serviceComponent
    private static let samsungService = AndroidTalkBackVariant.samsung.serviceComponent

    @Test("Samsung's TalkBack on, only Samsung's installed")
    func samsungOn() {
        let observation = AndroidTalkBackObservation(shellOutput: """
        com.example/.Other:\(Self.samsungService)
        1
        1
        installed:com.samsung.android.accessibility.talkback

        """)
        #expect(observation.enabledVariant == .samsung)
        #expect(observation.installedVariants == [.samsung])
        #expect(observation.exploresTouch)
        #expect(observation.state == ScreenReaderState(
            enabled: true, reader: .talkBack, variant: .samsung, installedVariants: [.samsung]
        ))
    }

    @Test("Off on a Galaxy with both: turning on would use Samsung's own")
    func bothInstalledOff() {
        let observation = AndroidTalkBackObservation(shellOutput: """
        null
        0
        0
        installed:com.samsung.android.accessibility.talkback
        installed:com.google.android.marvin.talkback
        """)
        #expect(!observation.enabled)
        #expect(observation.preferredVariant == .samsung)
        #expect(observation.state == ScreenReaderState(
            enabled: false, reader: .talkBack, variant: .samsung, installedVariants: [.samsung, .google]
        ))
    }

    @Test("Google's TalkBack on wins over the device's own build")
    func googleOnWithBoth() {
        let observation = AndroidTalkBackObservation(shellOutput: """
        \(Self.googleService)
        1
        1
        installed:com.google.android.marvin.talkback
        installed:com.samsung.android.accessibility.talkback
        """)
        #expect(observation.enabledVariant == .google)
        #expect(observation.state?.variant == .google)
        #expect(observation.state?.installedVariants == [.samsung, .google])
    }

    @Test("No TalkBack at all is a plain answer, not a failure: no state")
    func noneInstalled() {
        let observation = AndroidTalkBackObservation(shellOutput: "null\n0\n0\n")
        #expect(!observation.installed)
        #expect(observation.state == nil)
    }

    @Test("A service in the list with accessibility off is not on; the short component form counts")
    func accessibilityOffAndShortForm() {
        let off = AndroidTalkBackObservation(shellOutput: "\(Self.googleService)\n0\n0\ninstalled:com.google.android.marvin.talkback\n")
        #expect(off.enabledVariant == nil)
        let short = AndroidTalkBackObservation(
            shellOutput: "com.google.android.marvin.talkback/.TalkBackService\n1\n1\ninstalled:com.google.android.marvin.talkback\n"
        )
        #expect(short.enabledVariant == .google)
    }

    @Test("The state script always succeeds and asks for every known package")
    func scriptNeverFailsOnMissingPackage() {
        let script = AndroidTalkBackObservation.shellScript
        #expect(script.hasSuffix("done; true"))
        for variant in AndroidTalkBackVariant.known {
            #expect(script.contains(variant.packageName))
        }
    }

    @Test("Turning on adds the chosen build and drops any other TalkBack; the user's services stay")
    func enablingReplacesOtherBuild() {
        let settings = AndroidTalkBackSettings(
            enabledAccessibilityServices: "com.example/.Other:\(Self.googleService)",
            accessibilityEnabled: "1",
            defaultSpeechEngine: "com.samsung.SMT"
        )
        let enabled = settings.enablingTalkBack(.samsung)
        #expect(enabled.enabledAccessibilityServices == "com.example/.Other:\(Self.samsungService)")
        #expect(enabled.accessibilityEnabled == "1")
        #expect(enabled.defaultSpeechEngine == AndroidTalkBackSettings.trailSpeechEngine)
    }

    @Test("Turning off removes every TalkBack build")
    func disablingRemovesBoth() {
        let settings = AndroidTalkBackSettings(
            enabledAccessibilityServices: "\(Self.samsungService):com.example/.Other",
            accessibilityEnabled: "1",
            defaultSpeechEngine: nil
        )
        #expect(settings.disablingTalkBack().enabledAccessibilityServices == "com.example/.Other")
        let only = AndroidTalkBackSettings(
            enabledAccessibilityServices: Self.samsungService, accessibilityEnabled: "1", defaultSpeechEngine: nil
        )
        #expect(only.disablingTalkBack().enabledAccessibilityServices == nil)
        #expect(only.disablingTalkBack().accessibilityEnabled == "0")
    }
}

/// TalkBack 16.2+ turns the Enhanced keymap on at first activation: 16.0 (emulator) and Samsung's
/// 15.1 answer the Default keymap, Google's 17.1 (moto g54) the Enhanced one.
@Suite("Android TalkBack keymap")
struct AndroidTalkBackKeymapTests {
    @Test("The keymap follows the installed version; unknown stays Default")
    func keymapByVersion() {
        #expect(AndroidTalkBackKeymap(versionName: "16.0.0.123") == .standard)
        #expect(AndroidTalkBackKeymap(versionName: "16.1.9") == .standard)
        #expect(AndroidTalkBackKeymap(versionName: "15.1.01.1") == .standard)
        #expect(AndroidTalkBackKeymap(versionName: "16.2.00.13") == .enhanced)
        #expect(AndroidTalkBackKeymap(versionName: "17.1.0.1003738110") == .enhanced)
        #expect(AndroidTalkBackKeymap(versionName: nil) == .standard)
        #expect(AndroidTalkBackKeymap(versionName: "beta") == .standard)
    }

    @Test("The version is read from dumpsys's line")
    func versionLine() {
        #expect(AndroidTalkBackKeymap.versionName(shellOutput: "    versionName=17.1.0.1003738110\n")
            == "17.1.0.1003738110")
        #expect(AndroidTalkBackKeymap.versionName(shellOutput: "") == nil)
    }

    @Test("Enhanced clicks with Search+Space, not Search+Enter (Android's own Home)")
    func enhancedChords() {
        #expect(AndroidTalkBackShortcut.enhancedActivate.modifiers == ["Meta"])
        #expect(AndroidTalkBackShortcut.enhancedActivate.key == " ")
    }
}

@Suite("Android TalkBack original settings")
struct AndroidTalkBackOriginalTests {
    @Test("With no service enabled, the flag the Runner's own client raised is recorded as off")
    func runnerFlagIsNotTheUsers() {
        let read = AndroidTalkBackSettings(
            enabledAccessibilityServices: nil, accessibilityEnabled: "1", defaultSpeechEngine: "com.google.android.tts"
        )
        #expect(read.withoutTrailClientFlag().accessibilityEnabled == "0")
        #expect(read.withoutTrailClientFlag().defaultSpeechEngine == "com.google.android.tts")
    }

    @Test("A user's enabled service keeps the flag as read")
    func userServiceKeepsFlag() {
        let read = AndroidTalkBackSettings(
            enabledAccessibilityServices: "com.example/.Service", accessibilityEnabled: "1", defaultSpeechEngine: nil
        )
        #expect(read.withoutTrailClientFlag() == read)
    }
}

// Regression tests for https://github.com/ailtonvivaz/trail/issues/87
@Suite("Android TalkBack speech volume")
struct AndroidTalkBackSpeechVolumeTests {
    private static func read(volume: String) -> AndroidTalkBackSettings {
        AndroidTalkBackSettings(
            shellOutput: "null\n0\ncom.google.android.tts\n\(volume)\n", includesSpeechVolume: true
        )
    }

    @Test("Turning TalkBack on writes the full volume before the service that reads it")
    func fullVolumeComesFirst() throws {
        let script = Self.read(volume: "null").enablingTalkBack(.google).writeScript
        let volume = try #require(script.range(of: "settings put system volume_a11y_speaker 15"))
        let service = try #require(script.range(of: "settings put secure enabled_accessibility_services"))
        #expect(volume.upperBound < service.lowerBound)
    }

    @Test("Putting settings back restores the volume last, and only over the one Trail wrote", arguments: [
        ("null", "settings delete system volume_a11y_speaker >/dev/null"),
        ("7", "settings put system volume_a11y_speaker \(AndroidShell.quote("7"))"),
    ])
    func originalVolumeComesBack(stored: String, write: String) {
        #expect(Self.read(volume: stored).writeScript.hasSuffix(
            "; if [ \"$(settings get system volume_a11y_speaker)\" = 15 ]; then \(write); fi"
        ))
    }

    @Test("A device whose volume Trail does not manage never has it written")
    func unmanagedVolumeIsLeftAlone() {
        let phone = AndroidTalkBackSettings(shellOutput: "null\n0\ncom.google.android.tts\n")
        #expect(!phone.writeScript.contains("volume"))
        #expect(!phone.enablingTalkBack(.google).writeScript.contains("volume"))
        // TalkBack the person turned on: the volume is theirs on an Emulator too.
        #expect(!Self.read(volume: "7").disablingTalkBack().writeScript.contains("volume"))
    }

    @Test("A record saved without a volume still loads, and leaves the volume alone")
    func recordWithoutVolume() throws {
        let saved = Data(#"{"accessibilityEnabled":"0","defaultSpeechEngine":"com.google.android.tts"}"#.utf8)
        #expect(try JSONDecoder().decode(AndroidTalkBackSettings.self, from: saved).speechVolume == nil)
    }
}
