import Foundation

/// The screen reader a device ships: VoiceOver on iOS, TalkBack on Android.
///
/// Product surfaces that face a person name the reader itself; the contract stays generic
/// (`screenReader`) and carries the reader here.
public enum ScreenReaderKind: String, Codable, Hashable, Sendable, CaseIterable {
    case voiceOver
    case talkBack
}

/// Whether the device's screen reader is on. Carried as metadata by the device list, the
/// Perception snapshot and every input and scroll receipt, so an agent never finds it out by
/// trying.
public struct ScreenReaderState: Codable, Hashable, Sendable {
    public let enabled: Bool
    public let reader: ScreenReaderKind
    /// Which build of the reader: the one that is on, or, while off, the one turning it on would
    /// use. Nil where the platform has only one (VoiceOver).
    public let variant: ScreenReaderVariant?
    /// Every build of the reader the device has, from Trail's explicit list. Nil where the
    /// platform has only one.
    public let installedVariants: [ScreenReaderVariant]?
    /// False only where the reader is on but the host's touches reach the app, not the reader (a physical iPhone on
    /// iOS 26). Nil everywhere else: there a touch goes through the reader.
    public let touchReachesReader: Bool?

    public init(
        enabled: Bool,
        reader: ScreenReaderKind,
        variant: ScreenReaderVariant? = nil,
        installedVariants: [ScreenReaderVariant]? = nil,
        touchReachesReader: Bool? = nil
    ) {
        self.enabled = enabled
        self.reader = reader
        self.variant = variant
        self.installedVariants = installedVariants
        self.touchReachesReader = touchReachesReader
    }
}

/// A build of the reader. Android devices may ship Google's TalkBack, Samsung's own TalkBack
/// (One UI), or both; each is a distinct package and service, recognized from an explicit list.
public enum ScreenReaderVariant: String, Codable, Hashable, Sendable, CaseIterable {
    /// Google's TalkBack (`com.google.android.marvin.talkback`).
    case google
    /// Samsung's TalkBack on One UI (`com.samsung.android.accessibility.talkback`).
    case samsung
}

/// What a single action declares about the reader. A different state fails with
/// `screen_reader_state_mismatch` before anything runs; Trail never turns the reader on or off by
/// itself.
public enum ScreenReaderExpectation: String, Codable, Hashable, Sendable, CaseIterable {
    case on
    case off

    public var enabled: Bool { self == .on }
}

/// Platform capability of a Session whose platform has a screen reader.
///
/// The read must be cheap (a cached or host-local observation): it runs before every input and
/// scroll. A platform without a reader does not implement it; a device of the platform without
/// one (an Android image without TalkBack) answers nil.
public protocol ScreenReaderStateConnection: DeviceSessionConnection {
    func screenReaderState() async throws -> ScreenReaderState?
}

public extension ScreenReaderExpectation {
    /// Fails with `screen_reader_state_mismatch` when `state` is not what this expectation asks.
    /// `nil` state = the device has no screen reader, which reads as off.
    func check(_ state: ScreenReaderState?) throws {
        let enabled = state?.enabled ?? false
        guard enabled != self.enabled else { return }
        var details = [
            TrailErrorDetail(key: "expected", value: rawValue),
            TrailErrorDetail(key: "actual", value: enabled ? "on" : "off"),
        ]
        if let reader = state?.reader {
            details.append(TrailErrorDetail(key: "reader", value: reader.rawValue))
        }
        throw TrailError(
            code: .screenReaderStateMismatch,
            message: enabled
                ? "The screen reader is on and the action expects it off. Nothing ran. "
                    + "Turn it off with `trail screen-reader off` (MCP: set_screen_reader) or drop the expectation."
                : state == nil
                    ? "This device has no screen reader and the action expects it on. Nothing ran."
                    : "The screen reader is off and the action expects it on. Nothing ran. "
                        + "Turn it on with `trail screen-reader on` (MCP: set_screen_reader) or drop the expectation.",
            details: details
        )
    }
}

/// This daemon process, as the owner of a screen reader restore record: a record of another owner
/// is a daemon that died with the reader on, restored on the next acquisition.
public enum ScreenReaderRestoreOwner {
    public static let process = UUID().uuidString.lowercased()
}
