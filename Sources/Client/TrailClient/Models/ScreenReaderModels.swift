import Foundation

/// The target's reader is VoiceOver, TalkBack or an app-scoped simulation.
public enum ScreenReaderKind: String, Codable, Hashable, Sendable, CaseIterable {
    case voiceOver
    case talkBack
    case simulated
}

/// Whether the device's screen reader is on. Carried by the device list, the Perception snapshot
/// and every input and scroll receipt, so an agent never finds it out by trying (D9).
public struct ScreenReaderState: Codable, Hashable, Sendable {
    public let enabled: Bool
    public let reader: ScreenReaderKind
    /// Which build of the reader: the one that is on, or, while off, the one turning it on would
    /// use. Nil where the platform has only one (VoiceOver).
    public let variant: ScreenReaderVariant?
    /// Every build of the reader the device has. Nil where the platform has only one.
    public let installedVariants: [ScreenReaderVariant]?
    /// False when touches go straight to the app while the reader is on, as on
    /// app instances and physical iPhones on iOS 26. Nil elsewhere.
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

    /// The reader's name for a person: "VoiceOver", "TalkBack", "TalkBack (Samsung)".
    public var displayName: String {
        switch (reader, variant) {
        case (.voiceOver, _): "VoiceOver"
        case (.talkBack, .samsung): "TalkBack (Samsung)"
        case (.talkBack, _): "TalkBack"
        case (.simulated, _): "Simulated screen reader"
        }
    }

    /// The notice an input result carries when the reader is on but a touch reaches the app, not the reader
    /// (`touchReachesReader == false`: a physical iPhone on iOS 26). Nil otherwise. `driveWith` names the command
    /// that drives the reader on the calling surface (CLI or MCP).
    public func touchBypassNotice(driveWith: String) -> String? {
        guard enabled, touchReachesReader == false else { return nil }
        if reader == .simulated {
            return "This touch went directly to the app. Control the simulated screen reader with \(driveWith)."
        }
        return "VoiceOver is on, but on iOS 26 Trail's touches reach the app, not VoiceOver: this acted on the app "
            + "directly. To drive VoiceOver use \(driveWith)."
    }

    /// One line for the CLI and the MCP: "TalkBack (Samsung) on", plus every installed build
    /// when the device has more than one.
    public var summary: String {
        var line = "\(displayName) \(enabled ? "on" : "off")"
        if let installedVariants, installedVariants.count > 1 {
            line += " (installed: \(installedVariants.map(\.rawValue).joined(separator: ", ")))"
        }
        return line
    }
}

/// A build of the reader: Google's TalkBack or Samsung's own (One UI).
public enum ScreenReaderVariant: String, Codable, Hashable, Sendable, CaseIterable {
    case google
    case samsung
}

/// The reader state an action needs (`expectScreenReader`). A different state fails with
/// `screen_reader_state_mismatch` before anything runs.
public enum ScreenReaderExpectation: String, Codable, Hashable, Sendable, CaseIterable {
    case on
    case off
}

/// Commands of the reader's family (D14). A device announces only what it runs
/// (`trail tools`, operation `command.<name>`).
public enum ScreenReaderCommand: String, Codable, Hashable, Sendable, CaseIterable {
    case next, previous, first, last, activate, longPress
    case rotorNext, rotorPrevious, rotorDown, rotorUp
    case scrollUp, scrollDown, scrollLeft, scrollRight
    case escape, magicTap
}

/// How a command was carried out.
public enum ScreenReaderCommandPath: String, Codable, Hashable, Sendable {
    case readerCommand, keyboard, gesture, accessibilityAction
}

/// Where to move the reader's cursor: an element (the accessibility tree's `e<n>` id or an
/// accessibility identifier) or a normalized point.
public enum ScreenReaderCursorTarget: Hashable, Sendable {
    case element(id: String)
    case point(NormalizedPoint)
}

/// The element under the reader's focus. A field the device does not report is nil.
public struct ScreenReaderCursor: Codable, Hashable, Sendable {
    public let elementID: String?
    public let frame: NormalizedFrame?
    public let label: String?
    public let applicationID: String?
    /// The rotor option the reader is on (iOS); nil on Android, whose TalkBack does not report it.
    public var rotor: String? = nil

    public struct NormalizedFrame: Codable, Hashable, Sendable {
        public let x: Double
        public let y: Double
        public let width: Double
        public let height: Double
    }

    private enum CodingKeys: String, CodingKey {
        case elementID = "elementId"
        case frame, label, rotor
        case applicationID = "applicationId"
    }
}

/// Where one utterance came from.
public enum ScreenReaderUtteranceOrigin: String, Codable, Hashable, Sendable, CaseIterable {
    /// The reader spoke the element its cursor moved to.
    case element
    /// The app asked to speak (an announcement).
    case announcement
    /// Anything else the reader said: rotor, scroll position, alerts.
    case system
}

/// One phrase the reader spoke; `origin` says where it came from when the device tells.
public struct ScreenReaderUtterance: Codable, Hashable, Sendable {
    public let text: String
    public let timestamp: Date
    public let mark: UInt64
    /// The reader's id for one piece of feedback, shared by its phrases; nil when it gives none.
    public let group: String?
    public let interrupted: Bool?
    public let origin: ScreenReaderUtteranceOrigin?
    /// When the voice began saying it; nil when the device does not tell or it has not begun.
    public let startedAt: Date?
    /// When the voice stopped saying it, at its end or cut short; nil while it is said or untold.
    public let endedAt: Date?
}

extension ScreenReaderUtterance {
    /// One phrase as the CLI and the MCP summaries print it: the text, then its origin when the device tells.
    public var summaryText: String {
        origin.map { "\(text) (\($0.rawValue))" } ?? text
    }
}

public struct ApplicationAnnouncement: Codable, Hashable, Sendable {
    public let text: String
    public let kind: String
    public let priority: String?
    public let applicationID: String?
    public let timestamp: Date
    public let mark: UInt64

    private enum CodingKeys: String, CodingKey {
        case text, kind, priority
        case applicationID = "applicationId"
        case timestamp, mark
    }
}

/// The scale a reader shows its speech rate in; each reader keeps its own.
public enum ScreenReaderSpeechRateScale: String, Codable, Hashable, Sendable, CaseIterable {
    /// VoiceOver: its own slider position, 0...100 (50 is the default).
    case percent
    /// TalkBack: a multiple of the normal rate (1 is normal).
    case multiplier
}

/// The reader's speech rate on the device, in the reader's own scale.
public struct ScreenReaderSpeechRate: Codable, Hashable, Sendable {
    public let value: Double
    public let scale: ScreenReaderSpeechRateScale
    public let minimum: Double
    public let maximum: Double
    public let step: Double
    public let defaultValue: Double

    public init(
        value: Double,
        scale: ScreenReaderSpeechRateScale,
        minimum: Double,
        maximum: Double,
        step: Double,
        defaultValue: Double
    ) {
        self.value = value
        self.scale = scale
        self.minimum = minimum
        self.maximum = maximum
        self.step = step
        self.defaultValue = defaultValue
    }

    /// The same description holding another value (for the range's ends).
    public func with(_ value: Double) -> ScreenReaderSpeechRate {
        ScreenReaderSpeechRate(
            value: value,
            scale: scale,
            minimum: minimum,
            maximum: maximum,
            step: step,
            defaultValue: defaultValue
        )
    }

    /// The value as the reader shows it: "50%" on VoiceOver, "1.00×" on TalkBack. Locale-free:
    /// the CLI and the MCP print it as data.
    public var summary: String {
        switch scale {
        case .percent: "\(Int(value.rounded()))%"
        case .multiplier: String(format: "%.2f×", value)
        }
    }
}

public struct ScreenReaderStateResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let state: ScreenReaderState
    /// The reader's speech rate; nil where the device cannot read and set it.
    public let speechRate: ScreenReaderSpeechRate?
    /// Whether the reader shows what it says in its own caption panel on the screen; nil where
    /// the device cannot read and set it.
    public let captionPanel: Bool?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        state: ScreenReaderState,
        speechRate: ScreenReaderSpeechRate? = nil,
        captionPanel: Bool? = nil,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.state = state
        self.speechRate = speechRate
        self.captionPanel = captionPanel
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation, state, speechRate, captionPanel, metadata
    }
}

/// Receipt of a command or a cursor move (`command` nil).
public struct ScreenReaderCommandResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let command: ScreenReaderCommand?
    public let path: ScreenReaderCommandPath
    public let cursor: ScreenReaderCursor?
    public let utterances: [ScreenReaderUtterance]
    /// What the reader observably did; nil when the device cannot tell. `none` = neither the
    /// cursor nor the speech changed: the reader may not have received the command.
    public var effect: ScreenReaderCommandEffect? = nil
    public let elapsedMilliseconds: Double
    public let metadata: ResponseMetadata

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation, command, path, cursor, utterances, effect
        case elapsedMilliseconds = "elapsedMs"
        case metadata
    }
}

/// What the reader observably did in answer to a command or a cursor move.
public enum ScreenReaderCommandEffect: String, Codable, Hashable, Sendable, CaseIterable {
    case focusMoved
    case screenChanged
    case spoke
    case none
}

public extension ScreenReaderCommandResult {
    /// The warning the CLI and the MCP print with a receipt whose reader did not react.
    var noEffectWarning: String? {
        effect == ScreenReaderCommandEffect.none
            ? "The screen reader did not react: the cursor did not move and nothing was said. "
                + "Unless the cursor was already at the end, the reader may not have received the command."
            : nil
    }
}

public enum ScreenReaderReadKind: String, Codable, Hashable, Sendable, CaseIterable {
    case cursor, speech, announcements
}

/// The cursor, the speech or the announcements since a mark; read again from `next`.
public struct ScreenReaderReadResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let read: ScreenReaderReadKind
    public let cursor: ScreenReaderCursor?
    public let utterances: [ScreenReaderUtterance]?
    public let announcements: [ApplicationAnnouncement]?
    public let next: UInt64?
    public let metadata: ResponseMetadata

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation, read, cursor, utterances, announcements, next, metadata
    }
}
