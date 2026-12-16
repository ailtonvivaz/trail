import Darwin
import Foundation
import TrailLogging
import TrailRuntime
import TrailScreenRecording

/// What macOS has on record for System Audio Recording and Trail's responsible app. Reading never shows a prompt.
///
/// Core Audio does not report a missing permission: creating and starting a tap succeed and every buffer is
/// zeros. There is no public API to ask either, so this reads the privacy system's own answer
/// (`TCCAccessPreflight`). The responsible app is the one that started the daemon: Trail Desktop, or the
/// terminal the CLI ran in. An app whose Info.plist has no `NSAudioCaptureUsageDescription` is refused without a
/// prompt and stays `notDetermined`.
enum SystemAudioPermissionReader {
    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32

    private static let logger = TrailLogger(.ios, "system-audio-permission")

    private static let preflight: Preflight? = {
        let path = "/System/Library/PrivateFrameworks/TCC.framework/TCC"
        guard let library = dlopen(path, RTLD_NOW), let symbol = dlsym(library, "TCCAccessPreflight") else {
            logger.debug("System Audio Recording permission cannot be read on this macOS")
            return nil
        }
        return unsafeBitCast(symbol, to: Preflight.self)
    }()

    /// Nil when this macOS does not let Trail read it: unknown, never taken as granted or denied.
    static func read() -> SystemAudioPermission? {
        guard let preflight else { return nil }
        return permission(preflight: preflight("kTCCServiceAudioCapture" as CFString, nil))
    }

    static func permission(preflight: Int32) -> SystemAudioPermission? {
        switch preflight {
        case 0: .granted
        case 1: .denied
        case 2: .notDetermined
        default: nil
        }
    }
}

/// What a finished recording says about the permission, from what macOS has on record and whether the tap
/// delivered any sound.
enum SystemAudioTapEvidence {
    /// The permission the recording proved; nil when it proved nothing.
    ///
    /// Sound can only arrive with the permission. Without sound, the record decides: a granted or unreadable one
    /// is a silent simulator, anything else is macOS handing out zeros.
    static func permission(heardSound: Bool, onRecord: SystemAudioPermission?) -> SystemAudioPermission? {
        heardSound ? .granted : onRecord
    }

    /// Whether a block has any sample that is not zero (a negative zero is zero too).
    static func hasSound(_ samples: Data, format: ScreenAudioPCMBlock.SampleFormat) -> Bool {
        samples.withUnsafeBytes { bytes in
            switch format {
            case .float32: bytes.bindMemory(to: UInt32.self).contains { $0 & 0x7FFF_FFFF != 0 }
            case .int16: bytes.contains { $0 != 0 }
            }
        }
    }

    /// Whether the track is macOS's zeros and not the simulator's silence.
    static func isRefusal(heardSound: Bool, onRecord: SystemAudioPermission?) -> Bool {
        guard !heardSound, let onRecord else { return false }
        return onRecord != .granted
    }
}
