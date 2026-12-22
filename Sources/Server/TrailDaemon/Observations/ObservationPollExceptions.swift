import TrailAndroidToolsShared
import TrailRuntime

/// The last-resort polls of `/v0/observations`: states no platform signals, read on a timer while
/// somebody subscribes. The topics take their
/// interval from here, the observation log names the exception when it starts, and `trail doctor`
/// lists them, so a timer read is never silent. A safety read under a live signal is not an
/// exception; neither is `performance`, a sample by nature.
enum ObservationPollExceptions {
    /// Metro starting (or listing another target) has no event: the inspector socket attaches
    /// only after the app connects, and the process that starts Metro is not Trail's. Stopping is
    /// an event (the process behind it exits).
    static let metroStart = Entry(
        code: "metro_start",
        topics: ["reactNative"],
        platforms: [.iOS, .android],
        interval: .seconds(5),
        reason: "Metro starting has no event; stopping does."
    )

    /// Trail's camera grant changed in System Settings: macOS posts nothing to the app that holds
    /// (or lost) it. A client that learned of the change asks for the host catalog and the topic is pushed at once.
    static let macCameraGrant = Entry(
        code: "mac_camera_grant",
        topics: ["hostCameras"],
        platforms: [.iOS, .android],
        interval: .seconds(60),
        reason: "macOS posts no event when the camera grant changes in System Settings."
    )

    /// A locked Android Emulator stops the Runner, the source of the screen signal: the keyguard,
    /// the bouncer and the unlock are read every second until the Runner is back. A physical
    /// Android device locked since its boot has no Runner either, so its rotation lock (changed
    /// by the Runner's settings push) is read the same way.
    static let androidLockedRunner = Entry(
        code: "android_locked_runner",
        topics: ["deviceLock", "protectedScreen", "biometricPrompt", "rotationLock"],
        platforms: [.android],
        interval: .seconds(1),
        reason: "The lock screen stops the Runner, the source of the screen signal."
    )

    /// MMKV writes through a memory map, which inotify does not report: the content of an MMKV
    /// source on the Android Emulator is read on a timer while somebody observes it. Its files
    /// coming and going are still events.
    static let androidMMKV = Entry(
        code: "android_mmkv_mmap",
        topics: ["appDataContent"],
        platforms: [.android],
        interval: AndroidAppDataMMKV.readInterval,
        reason: "MMKV writes through a memory map, which inotify does not report."
    )

    /// A physical iPhone reports no turn by hand: its orientation (`devicecontrol`) is read while
    /// somebody observes its screen geometry.
    static let iOSDeviceOrientation = Entry(
        code: "ios_device_orientation",
        topics: ["screenGeometry"],
        platforms: [.iOS],
        interval: .milliseconds(500),
        reason: "A physical iPhone reports no turn by hand; only a read answers how it is held."
    )

    /// Accessibility settings changed by hand on a physical iPhone have no reliable push (the Darwin
    /// `com.apple.accessibility.cache.app.ax` notification fired only when VoiceOver turned on): read on a
    /// timer while somebody observes them, and at once on that notification or on any change Trail itself makes.
    /// VoiceOver is not here: `cache.vot` pushes every toggle, so the `screenReader` topic has none.
    /// The iOS Simulator and the Android Emulator keep their event sources and the plain safety read.
    static let iOSDeviceSettings = Entry(
        code: "ios_device_settings",
        topics: ["accessibilitySettings"],
        platforms: [.iOS],
        interval: .seconds(10),
        reason: "Settings changed by hand on a physical iPhone have no reliable push."
    )

    /// A physical iPhone's accessibility service pushes nothing when the screen changes (two pushes at the
    /// start of a subscription, none for a change made elsewhere): the tree of the app under test is read on a
    /// timer while somebody observes it, and the topic emits only when the reading changed.
    static let iOSDeviceScreenTree = Entry(
        code: "ios_device_screen_tree",
        topics: ["perception"],
        platforms: [.iOS],
        interval: .seconds(1),
        reason: "A physical iPhone's accessibility service does not push screen changes."
    )

    /// Core Audio notifies nothing when a simulator's level changes or a process that keeps its output open
    /// starts to sound: both are read while somebody observes the sound output, less often in silence. The
    /// Emulator's sound arrives as a stream and needs no read.
    static let iOSSimulatorSoundLevel = Entry(
        code: "ios_simulator_sound_level",
        topics: ["soundOutput"],
        platforms: [.iOS],
        interval: .milliseconds(100),
        reason: "Core Audio posts no event when what a process plays becomes audible."
    )

    static let all: [Entry] = [
        metroStart, macCameraGrant, androidLockedRunner, androidMMKV, iOSDeviceOrientation, iOSDeviceSettings,
        iOSDeviceScreenTree, iOSSimulatorSoundLevel,
    ]

    struct Entry: Sendable {
        /// Static so the log may print it in the clear.
        let code: StaticString
        let topics: [String]
        let platforms: [DevicePlatform]
        let interval: Duration
        let reason: String

        var report: ObservationPollException {
            let (seconds, attoseconds) = interval.components
            return ObservationPollException(
                code: "\(code)",
                topics: topics,
                platforms: platforms,
                intervalMilliseconds: Int(seconds) * 1_000 + Int(attoseconds / 1_000_000_000_000_000),
                reason: reason
            )
        }
    }
}
