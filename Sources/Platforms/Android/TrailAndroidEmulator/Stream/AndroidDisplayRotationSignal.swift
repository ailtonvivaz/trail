import Foundation
import TrailAndroidEmulatorControl
import TrailAndroidShared
import TrailRuntime

/// How the Emulator's host frame relates to the interface the guest draws.
///
/// The Emulator composes the panel's native buffer and turns it by the PHYSICAL rotation only (the
/// way the device is held: `Image.format.rotation`). The guest draws its interface into that native
/// buffer turned by its own display rotation (`Surface.ROTATION_*`), which can differ: an app that
/// forces landscape on a device held upright arrives as a portrait frame with the interface lying
/// on its side. Both measured on Emulator 37.2 (API 36).
enum AndroidEmulatorFrameRotation {
    /// Clockwise quarter turns the Emulator applied to the native buffer: one `emu rotate` turns
    /// the panel's top to the frame's right (`reverseLandscape`).
    static func clockwiseTurns(of rotation: AndroidEmulatorScreenRotation) -> Int {
        switch rotation {
        case .portrait: 0
        case .reverseLandscape: 1
        case .reversePortrait: 2
        case .landscape: 3
        }
    }

    /// Clockwise quarter turns that bring a host frame upright in the interface's orientation.
    /// `Surface.ROTATION_90` draws the interface a quarter turn clockwise on the native buffer, so
    /// the native buffer comes upright with `(4 - surfaceRotation)` clockwise turns; the frame was
    /// already turned by the physical rotation.
    static func uprightTurns(frame rotation: AndroidEmulatorScreenRotation, surfaceRotation: Int) -> Int {
        let content = (4 - surfaceRotation % 4) % 4
        return ((content - clockwiseTurns(of: rotation)) % 4 + 4) % 4
    }
}

/// Tells when the interface may have rotated: every global configuration change the guest logs
/// (`configuration_changed` in the `events` buffer: rotation, but also locale, dark mode, font
/// scale). The Android system pushes it, so a quiet screen costs nothing, and it needs no Runner (a
/// locked device and the boot animation have one too). The consumer re-reads the rotation on each.
protocol AndroidDisplayRotationSignaling: Sendable {
    /// Yields once per configuration change (and once at open: the log's newest entry), until
    /// closed. Ends with an error when the log stream dies.
    func changes() async throws -> AndroidLogLineSource
}

struct AndroidLogcatDisplayRotationSignal: AndroidDisplayRotationSignaling {
    let adbPath: String
    let serial: String
    let follower: any AndroidLogFollowing

    init(adbPath: String, serial: String, follower: any AndroidLogFollowing = AndroidSubprocessLogFollower()) {
        self.adbPath = adbPath
        self.serial = serial
        self.follower = follower
    }

    func changes() async throws -> AndroidLogLineSource {
        try await follower.open(
            Self.command(adbPath: adbPath, serial: serial),
            maximumLineBytes: 1_024,
            bufferCapacity: 8
        )
    }

    /// `-T 1` starts at the newest entry instead of replaying the buffer; only the
    /// `configuration_changed` tag passes.
    static func command(adbPath: String, serial: String) -> AndroidCommand {
        AndroidCommand(
            executable: adbPath,
            arguments: [
                "-s", serial, "logcat", "-b", "events", "-v", "brief", "-T", "1",
                "configuration_changed:I", "*:S",
            ]
        )
    }
}
