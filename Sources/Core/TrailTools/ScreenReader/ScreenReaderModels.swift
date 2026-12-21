import Foundation
import TrailRuntime

// `ScreenReaderKind` and `ScreenReaderState` live in TrailRuntime: the runtime carries the state
// on every input receipt.

/// Commands of the accessibility family: what a screen reader user does every day, run by the
/// reader itself through a deterministic path. The person's own one-finger gestures on the
/// mirror do not go through this family: they reach the reader as a finger.
///
/// A device announces only the commands it can run (`ScreenReaderOperation.command(_:)`).
public enum ScreenReaderCommand: String, Codable, Hashable, Sendable, CaseIterable {
    case next
    case previous
    case first
    case last
    case activate
    case longPress
    /// Picks the next rotor option (iOS) or reading control (Android): headings, links, controls…
    case rotorNext
    case rotorPrevious
    /// Moves to the next item of the chosen option, or adjusts the value of a slider or picker.
    case rotorDown
    case rotorUp
    case scrollUp
    case scrollDown
    case scrollLeft
    case scrollRight
    /// Goes back or dismisses an alert.
    case escape
    /// The screen's main action (play/pause, answer a call).
    case magicTap
}

/// How a command was carried out. Reported so a person or agent can see which path ran and so
/// tests can pin the choice; never an input.
public enum ScreenReaderCommandPath: String, Codable, Hashable, Sendable, CaseIterable {
    /// The reader's own command interface (iOS VoiceOver SPI).
    case readerCommand
    /// A keyboard shortcut of the reader: Android TalkBack with the AVD hardware keyboard, and VoiceOver on a physical
    /// iPhone/iPad through the Universal Control virtual keyboard.
    case keyboard
    /// A physical one-finger gesture the reader recognizes.
    case gesture
    /// An accessibility action on the element (press, scroll, focus).
    case accessibilityAction
}

/// What the reader did in answer to a command or a cursor move, as observed on the device. A
/// receipt never claims more than this: `none` means neither the cursor nor the speech changed,
/// which is what a gesture or shortcut the reader never received looks like (a Samsung phone
/// fed through scrcpy), and also what `next` on the last element looks like.
public enum ScreenReaderCommandEffect: String, Codable, Hashable, Sendable, CaseIterable {
    /// The cursor is on another element (speech may have come with it).
    case focusMoved
    /// Another screen or window came up (an activated item opened something).
    case screenChanged
    /// The cursor stayed, but the reader spoke (an action, a reading control, a scroll).
    case spoke
    /// Nothing observable changed.
    case none

    public static func observed(
        focusMoved: Bool,
        screenChanged: Bool = false,
        spoke: Bool
    ) -> ScreenReaderCommandEffect {
        if focusMoved { return .focusMoved }
        if screenChanged { return .screenChanged }
        return spoke ? .spoke : .none
    }
}

/// Where to move the reader's cursor.
public enum ScreenReaderCursorTarget: Hashable, Sendable {
    /// An element of the accessibility tree, by the tree's own id.
    case element(id: String)
    /// A normalized point of the screen; the reader focuses what is under it.
    case point(NormalizedPoint)
}

extension ScreenReaderCursorTarget: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case elementID
        case point
    }

    private enum Kind: String, Codable {
        case element
        case point
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .element:
            let id = try container.decode(String.self, forKey: .elementID)
            guard !id.isEmpty else {
                throw TrailError(code: .invalidArgument, message: "A screen reader cursor element id cannot be empty.")
            }
            self = .element(id: id)
        case .point:
            self = try .point(container.decode(NormalizedPoint.self, forKey: .point))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .element(id):
            try container.encode(Kind.element, forKey: .kind)
            try container.encode(id, forKey: .elementID)
        case let .point(point):
            try container.encode(Kind.point, forKey: .kind)
            try container.encode(point, forKey: .point)
        }
    }
}

/// The element the reader's cursor is on. A field the device does not report is omitted; the
/// Trail never derives it from text.
public struct ScreenReaderCursor: Codable, Hashable, Sendable {
    /// Id of the same element in the accessibility tree.
    public let elementID: String?
    public let frame: NormalizedRect?
    public let label: String?
    public let applicationID: String?
    /// The rotor option the reader is on, read from the reader itself (iOS). Nil on Android:
    /// TalkBack does not report its reading control, only speaks it when it changes.
    public let rotor: String?

    public init(
        elementID: String? = nil,
        frame: NormalizedRect? = nil,
        label: String? = nil,
        applicationID: String? = nil,
        rotor: String? = nil
    ) {
        self.elementID = elementID
        self.frame = frame
        self.label = label
        self.applicationID = applicationID
        self.rotor = rotor
    }
}

/// A position in the device's speech stream. Reading "since" a mark returns only what came
/// after it.
public struct ScreenReaderSpeechMark: Codable, Hashable, Sendable, Comparable {
    public let value: UInt64

    public init(_ value: UInt64) {
        self.value = value
    }

    public init(from decoder: any Decoder) throws {
        value = try decoder.singleValueContainer().decode(UInt64.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }

    public static func < (lhs: ScreenReaderSpeechMark, rhs: ScreenReaderSpeechMark) -> Bool {
        lhs.value < rhs.value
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

/// One phrase the reader spoke. `origin` says where it came from when the device tells; the reader's
/// own log gives the order, Trail never guesses from the text.
public struct ScreenReaderUtterance: Codable, Hashable, Sendable {
    public let text: String
    /// When the reader asked to say it.
    public let timestamp: Date
    public let mark: ScreenReaderSpeechMark
    /// The reader's own id for one piece of feedback, shared by its phrases (an element's name and
    /// role; its hint is another piece). Nil when the reader does not give one.
    public let group: String?
    /// True when the reader cut this phrase short for the next one (or dropped it before it began);
    /// nil when the device does not tell or the phrase is still being said.
    public let interrupted: Bool?
    /// What the utterance came from; nil when the device does not tell.
    public let origin: ScreenReaderUtteranceOrigin?
    /// When the voice began saying it; nil when the device does not tell, it has not begun yet, or
    /// it was dropped before it began.
    public let startedAt: Date?
    /// When the voice stopped saying it, at its end or cut short; nil when the device does not
    /// tell or it is still being said.
    public let endedAt: Date?

    public init(
        text: String,
        timestamp: Date,
        mark: ScreenReaderSpeechMark,
        group: String? = nil,
        interrupted: Bool? = nil,
        origin: ScreenReaderUtteranceOrigin? = nil,
        startedAt: Date? = nil,
        endedAt: Date? = nil
    ) {
        self.text = text
        self.timestamp = timestamp
        self.mark = mark
        self.group = group
        self.interrupted = interrupted
        self.origin = origin
        self.startedAt = startedAt
        self.endedAt = endedAt
    }

    /// True once the device has said everything it will about this phrase: it ended, or was
    /// dropped before it began. A device that tells nothing about timing never settles a phrase.
    public var isSettled: Bool {
        endedAt != nil || (interrupted == true && startedAt == nil)
    }
}

public enum ApplicationAnnouncementKind: String, Codable, Hashable, Sendable, CaseIterable {
    /// An element-less announcement (`announceForAccessibility`, `AccessibilityNotification.Announcement`).
    case announcement
    case screenChanged
    case layoutChanged
    /// A live region changed (Android).
    case liveRegion
    case paneTitle
}

public enum ApplicationAnnouncementPriority: String, Codable, Hashable, Sendable, CaseIterable {
    case polite
    case assertive
}

/// Something the app asked the reader to say without moving the cursor.
public struct ApplicationAnnouncement: Codable, Hashable, Sendable {
    public let text: String
    public let kind: ApplicationAnnouncementKind
    public let priority: ApplicationAnnouncementPriority?
    public let applicationID: String?
    public let timestamp: Date
    public let mark: ScreenReaderSpeechMark

    public init(
        text: String,
        kind: ApplicationAnnouncementKind,
        priority: ApplicationAnnouncementPriority? = nil,
        applicationID: String? = nil,
        timestamp: Date,
        mark: ScreenReaderSpeechMark
    ) {
        self.text = text
        self.kind = kind
        self.priority = priority
        self.applicationID = applicationID
        self.timestamp = timestamp
        self.mark = mark
    }
}

/// The scale a reader shows its speech rate in. Each reader keeps its own: converting
/// between them is not faithful, so the value always travels in the reader's scale.
public enum ScreenReaderSpeechRateScale: String, Codable, Hashable, Sendable, CaseIterable {
    /// VoiceOver: the position of its own slider, 0...100 (50 is the default). Not "2x faster".
    case percent
    /// TalkBack: a multiplier of the normal rate (1 is normal).
    case multiplier
}

/// The reader's speech rate on the device, in the reader's own scale, with the range the reader
/// offers. Trail never writes outside `minimum...maximum`.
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

    /// The same rate description holding another value.
    public func with(value: Double) -> ScreenReaderSpeechRate {
        ScreenReaderSpeechRate(
            value: value,
            scale: scale,
            minimum: minimum,
            maximum: maximum,
            step: step,
            defaultValue: defaultValue
        )
    }

    /// Fails with `invalid_argument` when `value` is outside the range the reader offers.
    public func validate(_ value: Double) throws {
        guard value.isFinite, value >= minimum, value <= maximum else {
            throw TrailError(
                code: .invalidArgument,
                message: "The speech rate must be between \(Self.format(minimum)) and \(Self.format(maximum)) "
                    + "(\(scale.rawValue)) on this reader.",
                details: [
                    .init(key: "field", value: "speechRate"),
                    .init(key: "value", value: Self.format(value)),
                    .init(key: "minimum", value: Self.format(minimum)),
                    .init(key: "maximum", value: Self.format(maximum)),
                    .init(key: "scale", value: scale.rawValue),
                ]
            )
        }
    }

    private static func format(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }
}

/// Operation identifiers announced under `ToolCapabilityID.screenReader`. A command the device
/// cannot run is simply not announced.
public enum ScreenReaderOperation {
    public static let state = "state"
    public static let enable = "enable"
    public static let disable = "disable"
    public static let cursorRead = "cursor.read"
    public static let cursorMove = "cursor.move"
    public static let speechRead = "speech.read"
    public static let speechStream = "speech.stream"
    public static let announcementsRead = "announcements.read"
    /// Writes the reader's speech rate; announced only where the device can read and write it.
    public static let speechRateSet = "speechRate.set"
    /// Shows or hides the reader's own caption panel; announced only where the device can.
    public static let captionPanelSet = "captionPanel.set"

    public static func command(_ command: ScreenReaderCommand) -> String {
        "command.\(command.rawValue)"
    }

    /// The command an operation identifier names, or nil when it names none.
    public static func command(named operationID: String) -> ScreenReaderCommand? {
        guard operationID.hasPrefix("command.") else { return nil }
        return ScreenReaderCommand(rawValue: String(operationID.dropFirst("command.".count)))
    }
}

// MARK: - Provider payloads

/// What a provider reports after a command or a cursor move.
public struct ScreenReaderCommandProviderPayload: Sendable {
    public let path: ScreenReaderCommandPath
    public let cursor: ScreenReaderCursor?
    public let utterances: [ScreenReaderUtterance]
    /// Nil when the device cannot observe the reader (no cursor nor speech source).
    public let effect: ScreenReaderCommandEffect?

    public init(
        path: ScreenReaderCommandPath,
        cursor: ScreenReaderCursor?,
        utterances: [ScreenReaderUtterance],
        effect: ScreenReaderCommandEffect? = nil
    ) {
        self.path = path
        self.cursor = cursor
        self.utterances = utterances
        self.effect = effect
    }
}

/// A command or cursor move the reader has been sent, and the wait for what it then says. The device takes the
/// next action as soon as the command is sent: a person can swipe again while the reader still speaks, and the
/// reader stops for it. Only `receipt` waits for the speech.
public struct ScreenReaderCommandDispatch: Sendable {
    public let receipt: @Sendable () async throws -> ScreenReaderCommandProviderPayload

    public init(receipt: @escaping @Sendable () async throws -> ScreenReaderCommandProviderPayload) {
        self.receipt = receipt
    }

    /// A receipt known when the command was sent.
    public static func sent(_ payload: ScreenReaderCommandProviderPayload) -> Self {
        Self { payload }
    }
}

/// Speech or announcements read since a mark, with the mark to read from next time.
public struct ScreenReaderSpeechProviderPayload: Sendable {
    public let utterances: [ScreenReaderUtterance]
    public let next: ScreenReaderSpeechMark

    public init(utterances: [ScreenReaderUtterance], next: ScreenReaderSpeechMark) {
        self.utterances = utterances
        self.next = next
    }
}

public struct ApplicationAnnouncementsProviderPayload: Sendable {
    public let announcements: [ApplicationAnnouncement]
    public let next: ScreenReaderSpeechMark

    public init(announcements: [ApplicationAnnouncement], next: ScreenReaderSpeechMark) {
        self.announcements = announcements
        self.next = next
    }
}

// MARK: - Results

public struct ScreenReaderStateResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let state: ScreenReaderState
    /// The reader's speech rate; nil where the device cannot read and write it. Read here, not
    /// in `state`: the state rides every input receipt and must stay a cheap read.
    public let speechRate: ScreenReaderSpeechRate?
    /// Whether the reader shows what it says in its own caption panel on the screen; nil where
    /// the device cannot read and set it. Read here for the same reason as `speechRate`.
    public let captionPanel: Bool?

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        state: ScreenReaderState,
        speechRate: ScreenReaderSpeechRate? = nil,
        captionPanel: Bool? = nil
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.state = state
        self.speechRate = speechRate
        self.captionPanel = captionPanel
    }
}

/// Receipt of a command or a cursor move. `command` is nil for a cursor move.
public struct ScreenReaderCommandResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let command: ScreenReaderCommand?
    public let path: ScreenReaderCommandPath
    public let cursor: ScreenReaderCursor?
    public let utterances: [ScreenReaderUtterance]
    /// What the reader observably did; nil when the device cannot tell.
    public let effect: ScreenReaderCommandEffect?
    public let elapsedMilliseconds: Double

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        command: ScreenReaderCommand?,
        path: ScreenReaderCommandPath,
        cursor: ScreenReaderCursor?,
        utterances: [ScreenReaderUtterance],
        effect: ScreenReaderCommandEffect? = nil,
        elapsedMilliseconds: Double
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.command = command
        self.path = path
        self.cursor = cursor
        self.utterances = utterances
        self.effect = effect
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

public struct ScreenReaderCursorResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    /// Nil when the reader is on but its cursor is on nothing the device reports.
    public let cursor: ScreenReaderCursor?

    public init(deviceID: DeviceID, sessionID: String, generation: UInt64, cursor: ScreenReaderCursor?) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.cursor = cursor
    }
}

public struct ScreenReaderSpeechResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let utterances: [ScreenReaderUtterance]
    public let next: ScreenReaderSpeechMark

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        utterances: [ScreenReaderUtterance],
        next: ScreenReaderSpeechMark
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.utterances = utterances
        self.next = next
    }
}

public struct ApplicationAnnouncementsResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let announcements: [ApplicationAnnouncement]
    public let next: ScreenReaderSpeechMark

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        announcements: [ApplicationAnnouncement],
        next: ScreenReaderSpeechMark
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.announcements = announcements
        self.next = next
    }
}
