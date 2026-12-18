import Foundation

public enum InputLimits {
    public static let maximumTextBytes = 16 * 1_024
    public static let maximumSelectorBytes = 16 * 1_024
    public static let maximumApplicationIDBytes = 255
    public static let maximumDurationMilliseconds: UInt64 = 10_000
}

public struct NormalizedPoint: Codable, Sendable, Hashable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) throws {
        guard x.isFinite, y.isFinite, (0 ... 1).contains(x), (0 ... 1).contains(y) else {
            throw TrailError(
                code: .invalidArgument,
                message: "Normalized input coordinates must be finite values in 0...1."
            )
        }
        self.x = x
        self.y = y
    }

    private enum CodingKeys: String, CodingKey {
        case x
        case y
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            x: container.decode(Double.self, forKey: .x),
            y: container.decode(Double.self, forKey: .y)
        )
    }
}

/// One phase of a human pointer gesture carried by the mirror's connection-scoped stream.
/// Finite automation actions remain modeled by `InputAction`; this type deliberately preserves
/// pointer lifetime so a UI does not wait for mouse-up before dispatching touch input.
public enum InteractivePointerPhase: String, Codable, Sendable, Hashable, CaseIterable {
    case began
    case moved
    case ended
    case cancelled
}

/// One finger of an interactive pointer frame. `id` stays the same while the finger is down; it
/// may be reused by a later finger once this one has ended or been cancelled.
public struct InteractivePointerContact: Sendable, Hashable {
    /// Highest finger identifier (Android's slot limit is 10; the touch reports take 0...9).
    public static let maximumIdentifier: UInt8 = 9

    public let id: UInt8
    public let phase: InteractivePointerPhase
    public let point: NormalizedPoint

    public init(id: UInt8, phase: InteractivePointerPhase, point: NormalizedPoint) throws {
        guard id <= Self.maximumIdentifier else {
            throw TrailError(
                code: .invalidArgument,
                message: "An interactive pointer contact ID must be 0 through \(Self.maximumIdentifier)."
            )
        }
        self.id = id
        self.phase = phase
        self.point = point
    }
}

/// One frame of a live pointer gesture: every finger down in it, each with its own phase, so
/// fingers come down and lift one by one. The gesture lives from
/// its first frame (every contact `began`) until a frame whose contacts are all `ended` or
/// `cancelled`. A contact that ended or was cancelled leaves the next frame; one that is still down
/// appears in every frame (`moved` when it did not begin or lift). Ordering rules that depend on the
/// previous frame (a `began` once per id, `moved` only for a finger down) are checked by the
/// stream's pointer controller, not here.
public struct InteractivePointerEvent: Sendable, Hashable {
    /// Most fingers down at once in one interactive frame.
    public static let maximumFingerCount = 5

    public let gestureID: String
    public let sequence: UInt64
    /// Every finger of the frame, in a stable order (by first `began`).
    public let contacts: [InteractivePointerContact]

    /// Every finger's point, in `contacts` order.
    public var points: [NormalizedPoint] { contacts.map(\.point) }
    /// The first finger: the whole gesture for a single finger.
    public var point: NormalizedPoint { contacts[0].point }
    public var fingerCount: Int { contacts.count }
    /// The frame's phase as a whole: `began` when every contact began, `ended`/`cancelled` when
    /// every contact lifted (cancelled when any of them was cancelled), else `moved`. For a single
    /// finger it is that finger's phase.
    public var phase: InteractivePointerPhase {
        let phases = contacts.map(\.phase)
        if phases.allSatisfy({ $0 == .began }) { return .began }
        if phases.allSatisfy({ $0 == .ended || $0 == .cancelled }) {
            return phases.contains(.cancelled) ? .cancelled : .ended
        }
        return .moved
    }
    /// The frame lifts every finger: the gesture's last frame.
    public var isFinal: Bool { contacts.allSatisfy { $0.phase == .ended || $0.phase == .cancelled } }

    public init(
        gestureID: String,
        sequence: UInt64,
        phase: InteractivePointerPhase,
        point: NormalizedPoint
    ) throws {
        try self.init(gestureID: gestureID, sequence: sequence, phase: phase, points: [point])
    }

    /// Fingers that come down and lift together (ids 0...N-1, all in `phase`): the fixed-count
    /// gesture the Desktop and the automation planner send.
    public init(
        gestureID: String,
        sequence: UInt64,
        phase: InteractivePointerPhase,
        points: [NormalizedPoint]
    ) throws {
        guard points.count <= Int(InteractivePointerContact.maximumIdentifier) + 1 else {
            throw TrailError(
                code: .invalidArgument,
                message: "An interactive pointer frame carries 1 through \(Self.maximumFingerCount) fingers."
            )
        }
        try self.init(
            gestureID: gestureID,
            sequence: sequence,
            contacts: points.enumerated().map { index, point in
                try InteractivePointerContact(id: UInt8(index), phase: phase, point: point)
            }
        )
    }

    public init(gestureID: String, sequence: UInt64, contacts: [InteractivePointerContact]) throws {
        guard !gestureID.isEmpty, gestureID.utf8.count <= 256 else {
            throw TrailError(
                code: .invalidArgument,
                message: "The interactive pointer gesture ID must contain 1 through 256 UTF-8 bytes."
            )
        }
        guard sequence > 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "The interactive pointer sequence must be positive."
            )
        }
        guard (1 ... Self.maximumFingerCount).contains(contacts.count) else {
            throw TrailError(
                code: .invalidArgument,
                message: "An interactive pointer frame carries 1 through \(Self.maximumFingerCount) fingers."
            )
        }
        guard Set(contacts.map(\.id)).count == contacts.count else {
            throw TrailError(
                code: .invalidArgument,
                message: "An interactive pointer frame repeats a contact ID."
            )
        }
        self.gestureID = gestureID
        self.sequence = sequence
        self.contacts = contacts
    }
}

public struct InputDuration: Codable, Sendable, Hashable {
    public let milliseconds: UInt64

    public init(milliseconds: UInt64) throws {
        guard milliseconds <= InputLimits.maximumDurationMilliseconds else {
            throw TrailError(
                code: .invalidArgument,
                message: "Input duration exceeds the 10 second limit."
            )
        }
        self.milliseconds = milliseconds
    }

    private enum CodingKeys: String, CodingKey {
        case milliseconds
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(milliseconds: container.decode(UInt64.self, forKey: .milliseconds))
    }
}

public struct ElementTarget: Sendable, Hashable {
    public let stableID: String?
    public let accessibilityIdentifier: String?
    public let label: String?
    public let title: String?
    public let text: String?
    public let role: PerceptionRole?
    public let ordinal: Int?

    public init(
        stableID: String? = nil,
        accessibilityIdentifier: String? = nil,
        label: String? = nil,
        title: String? = nil,
        text: String? = nil,
        role: PerceptionRole? = nil,
        ordinal: Int? = nil
    ) throws {
        let fields = [
            ("accessibilityIdentifier", accessibilityIdentifier),
            ("label", label),
            ("title", title),
            ("text", text),
        ]
        guard stableID != nil || fields.contains(where: { $0.1 != nil }) || role != nil else {
            throw TrailError(
                code: .invalidArgument,
                message: "An element target requires at least one semantic selector."
            )
        }
        if let stableID {
            guard stableID.hasPrefix("stable-"), stableID.count == 71,
                  stableID.dropFirst(7).utf8.allSatisfy({ byte in
                      (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
                  })
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Element stable ID must be a canonical SHA-256 identity."
                )
            }
        }
        for (name, value) in fields {
            if let value {
                try Self.validateSelector(value, field: name)
            }
        }
        if let ordinal, ordinal < 0 {
            throw TrailError(
                code: .invalidArgument,
                message: "Element target ordinal must be zero or greater."
            )
        }
        self.stableID = stableID
        self.accessibilityIdentifier = accessibilityIdentifier
        self.label = label
        self.title = title
        self.text = text
        self.role = role
        self.ordinal = ordinal
    }

    private static func validateSelector(_ value: String, field: String) throws {
        guard !value.isEmpty,
              value.lengthOfBytes(using: .utf8) <= InputLimits.maximumSelectorBytes,
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Element selector is empty, oversized, or contains control characters.",
                details: [.init(key: "field", value: field)]
            )
        }
    }
}

public enum InputKey: String, Codable, Sendable, Hashable, CaseIterable {
    case `return`
    case deleteBackward
    case tab
    case escape
    case space
    case arrowUp
    case arrowDown
    case arrowLeft
    case arrowRight
}

/// A modifier held around a key (`press_key`). The names are Trail's own; each platform maps them to
/// its left-hand modifier key. The wire and the CLI order is `allCases` order.
public enum InputKeyModifier: String, Codable, Sendable, Hashable, CaseIterable {
    case shift
    case control
    case option
    case command

    /// HID keyboard usage (page 0x07) of the left-hand modifier key.
    public var hidUsage: UInt16 {
        switch self {
        case .control: 0xE0
        case .shift: 0xE1
        case .option: 0xE2
        case .command: 0xE3
        }
    }

    /// `modifiers` in the stable `allCases` order (shift, control, option, command).
    public static func ordered(_ modifiers: Set<InputKeyModifier>) -> [InputKeyModifier] {
        allCases.filter(modifiers.contains)
    }
}

/// A physical button on the device body. Which ones a device has comes from its provider (the
/// iOS Simulator's DeviceKit chrome, the Android emulator's key set); the names are Trail's own.
public enum HardwareButton: String, Codable, Sendable, Hashable, CaseIterable {
    case volumeUp
    case volumeDown
    case power
    case action
    case cameraControl
}

/// One edge of a hardware button press. A held button is `down` until its `up`, exactly as a
/// finger on the device: the device, not Trail, decides what a long hold means.
public enum HardwareButtonPhase: String, Codable, Sendable, Hashable, CaseIterable {
    case down
    case up
}

public enum PhysicalInputAction: Sendable, Hashable {
    case tap(point: NormalizedPoint)
    case doubleTap(point: NormalizedPoint)
    case longPress(point: NormalizedPoint, duration: InputDuration)
    case swipe(from: NormalizedPoint, to: NormalizedPoint, duration: InputDuration)
    case drag(
        from: NormalizedPoint,
        to: NormalizedPoint,
        holdDuration: InputDuration,
        moveDuration: InputDuration
    )
    case typeFocused(text: String)
    /// A key with the modifiers held around it (`Shift+Return`: `.pressKey(.return, modifiers: [.shift])`).
    case pressKey(InputKey, modifiers: Set<InputKeyModifier> = [])
    case home
    case back(bestEffort: Bool)
    case appSwitcher
    case shake
    /// A finite press: `down`, `hold`, then `up`. Live holds driven by a person use the screen
    /// stream's `button` command instead.
    case pressButton(HardwareButton, hold: InputDuration)
    /// Two to five fingers at once (one through five for `MultiTouchGesture.paths`): pinch,
    /// rotation, a multi-finger tap or swipe. Platforms play its `MultiTouchPlan`.
    case multiTouch(MultiTouchGesture)
}

public enum ElementInputAction: Sendable, Hashable {
    case tap(application: ApplicationTarget, query: ElementQuery)
    case doubleTap(application: ApplicationTarget, query: ElementQuery)
    case longPress(application: ApplicationTarget, query: ElementQuery, duration: InputDuration)
    case type(application: ApplicationTarget, query: ElementQuery, text: String)
    /// Replaces the field's whole value with `text`; an empty `text` clears it. Unlike `type`,
    /// which appends at the caret, the field ends with `text` as the app formats it. The receipt
    /// echoes what the field holds afterwards (`ActionReceipt.typedField`) without judging it.
    case fill(application: ApplicationTarget, query: ElementQuery, text: String)
    /// Several fingers around the element's center (a two-finger tap, a pinch). The Runtime
    /// resolves the query exactly as for `tap`, then plays the gesture as a physical
    /// `MultiTouchGesture` at the element's center.
    case multiTouch(application: ApplicationTarget, query: ElementQuery, gesture: ElementMultiTouch)
}

extension ElementInputAction {
    public var application: ApplicationTarget {
        switch self {
        case let .tap(value, _), let .doubleTap(value, _), let .longPress(value, _, _),
             let .type(value, _, _), let .fill(value, _, _), let .multiTouch(value, _, _):
            value
        }
    }

    public var query: ElementQuery {
        switch self {
        case let .tap(_, value), let .doubleTap(_, value), let .longPress(_, value, _),
             let .type(_, value, _), let .fill(_, value, _), let .multiTouch(_, value, _):
            value
        }
    }
}

public enum InputAction: Sendable, Hashable {
    case physical(PhysicalInputAction)
    case element(ElementInputAction)
}

extension InputAction {
    /// An element action that writes into a text field (`type`, `fill`, a clear), whose receipt
    /// echoes the field when the completion read the screen afterwards.
    var entersText: Bool {
        switch self {
        case .element(.type), .element(.fill): true
        default: false
        }
    }
}

/// Adapter-facing action after the Runtime has selected an app and grounded one fresh snapshot.
public enum PlatformElementInputAction: Sendable, Hashable {
    case tap(applicationID: String, target: ElementTarget)
    case doubleTap(applicationID: String, target: ElementTarget)
    case longPress(applicationID: String, target: ElementTarget, duration: InputDuration)
    case type(applicationID: String, target: ElementTarget, text: String)
    /// Replace the identified editor's whole value. The receipt echoes the field afterwards.
    case fill(applicationID: String, target: ElementTarget, text: String)
}

extension PlatformElementInputAction {
    public var target: ElementTarget {
        switch self {
        case let .tap(_, target), let .doubleTap(_, target):
            target
        case let .longPress(_, target, _), let .type(_, target, _), let .fill(_, target, _):
            target
        }
    }

    public var applicationID: String {
        switch self {
        case let .tap(applicationID, _), let .doubleTap(applicationID, _):
            applicationID
        case let .longPress(applicationID, _, _), let .type(applicationID, _, _),
             let .fill(applicationID, _, _):
            applicationID
        }
    }
}

public enum PlatformInputAction: Sendable, Hashable {
    case physical(PhysicalInputAction)
    case element(PlatformElementInputAction)
}

public struct PlatformInputActionRequest: Sendable, Hashable {
    public let actionID: String
    public let action: PlatformInputAction
    /// The element the Runtime resolved, for a platform that grounds in the Runtime
    /// (`ElementGrounding.runtime`). Absent for physical input and for a platform that resolves
    /// the target itself.
    public let grounding: GroundedElement?
    /// See `InputActionRequest.scrollsPastScreenReader`.
    public let scrollsPastScreenReader: Bool

    public init(
        actionID: String,
        action: PlatformInputAction,
        grounding: GroundedElement? = nil,
        scrollsPastScreenReader: Bool = false
    ) {
        self.actionID = actionID
        self.action = action
        self.grounding = grounding
        self.scrollsPastScreenReader = scrollsPastScreenReader
    }
}

public struct InputActionRequest: Sendable, Hashable {
    public let actionID: String
    public let action: InputAction
    public let completion: InputCompletionPolicy
    /// Scroll until the element is actionable before acting (`ScrollEngine`, direction
    /// `auto`). Explicit only, never implied; element actions only.
    public let scrollIntoView: Bool
    /// The reader state this action needs; checked before anything runs.
    public let expectScreenReader: ScreenReaderExpectation?
    /// A swipe the app must get as a scroll even with a screen reader on, which reads a
    /// one-finger swipe as its own gesture: the platform scrolls the way a person does with the
    /// reader on (TalkBack: two fingers). Set by the scroll operation; physical swipe only.
    public let scrollsPastScreenReader: Bool

    public init(
        actionID: String,
        action: InputAction,
        completion: InputCompletionPolicy = .dispatch,
        scrollIntoView: Bool = false,
        expectScreenReader: ScreenReaderExpectation? = nil,
        scrollsPastScreenReader: Bool = false
    ) throws {
        guard let uuid = UUID(uuidString: actionID),
              uuid.uuidString.lowercased() == actionID
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Input action ID must be a canonical lowercase UUID."
            )
        }
        try Self.validate(action)
        try Self.validate(completion, for: action)
        if scrollsPastScreenReader {
            guard case .physical(.swipe) = action else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "`scrollsPastScreenReader` only applies to a physical swipe."
                )
            }
        }
        if scrollIntoView, case .physical = action {
            throw TrailError(
                code: .invalidArgument,
                message: "`scrollIntoView` only applies to an element action."
            )
        }
        self.actionID = actionID
        self.action = action
        self.completion = completion
        self.scrollIntoView = scrollIntoView
        self.expectScreenReader = expectScreenReader
        self.scrollsPastScreenReader = scrollsPastScreenReader
    }

    private static func validate(
        _ completion: InputCompletionPolicy,
        for action: InputAction
    ) throws {
        guard completion.mode != .element else {
            throw TrailError(
                code: .invalidArgument,
                message: "Element mode is for explicit waits; an input completes by dispatch, change or settled."
            )
        }
        guard completion.mode != .dispatch else { return }
        switch action {
        case let .element(action):
            let application = action.application
            if case let .identifier(applicationID) = application,
               let requested = completion.applicationID,
               requested != applicationID
            {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Input and synchronization application identifiers must agree."
                )
            }
        case .physical:
            guard !completion.signal.includesSemantic || completion.applicationID != nil else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Semantically synchronized physical input requires an application identifier."
                )
            }
        }
    }

    private static func validate(_ action: InputAction) throws {
        switch action {
        case let .physical(action):
            switch action {
            case .tap, .doubleTap, .pressKey, .home, .back, .appSwitcher, .shake, .pressButton:
                break
            case let .longPress(_, duration):
                try require(duration, atLeast: 250, field: "duration")
            case let .swipe(from, to, duration):
                try requireDistinct(from, to)
                try require(duration, atLeast: 50, field: "duration")
            case let .drag(from, to, _, moveDuration):
                try requireDistinct(from, to)
                try require(moveDuration, atLeast: 50, field: "moveDuration")
            case let .typeFocused(text):
                try validateText(text)
            case let .multiTouch(gesture):
                try gesture.validate()
            }
        case let .element(action):
            switch action {
            case let .tap(application, _), let .doubleTap(application, _):
                try validate(application)
            case let .longPress(application, _, duration):
                try validate(application)
                try require(duration, atLeast: 250, field: "duration")
            case let .type(application, _, text):
                try validate(application)
                try validateText(text)
            case let .fill(application, _, text):
                try validate(application)
                try validateFillText(text)
            case let .multiTouch(application, _, gesture):
                try validate(application)
                try gesture.validate()
            }
        }
    }

    private static func validate(_ application: ApplicationTarget) throws {
        if case let .identifier(value) = application {
            _ = try ApplicationTarget(identifier: value)
        }
    }

    private static func validateText(_ text: String) throws {
        guard !text.isEmpty,
              text.lengthOfBytes(using: .utf8) <= InputLimits.maximumTextBytes
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Input text must contain 1...16384 UTF-8 bytes."
            )
        }
    }

    /// A fill's text may be empty: that is the clear.
    private static func validateFillText(_ text: String) throws {
        guard text.lengthOfBytes(using: .utf8) <= InputLimits.maximumTextBytes else {
            throw TrailError(
                code: .invalidArgument,
                message: "Fill text must contain 0...16384 UTF-8 bytes."
            )
        }
    }

    private static func require(
        _ duration: InputDuration,
        atLeast minimum: UInt64,
        field: String
    ) throws {
        guard duration.milliseconds >= minimum else {
            throw TrailError(
                code: .invalidArgument,
                message: "Input duration is below the supported minimum.",
                details: [.init(key: "field", value: field)]
            )
        }
    }

    private static func requireDistinct(
        _ from: NormalizedPoint,
        _ to: NormalizedPoint
    ) throws {
        guard from != to else {
            throw TrailError(
                code: .invalidArgument,
                message: "Swipe and drag require distinct start and end points."
            )
        }
    }
}

public enum InputActionKind: String, Codable, Sendable, Hashable, CaseIterable {
    case tap
    case doubleTap
    case longPress
    case swipe
    case drag
    case type
    case fill
    case pressKey
    case home
    case back
    case appSwitcher
    case shake
    case pressButton
    case pinch
    /// `MultiTouchGesture.paths`: fingers on paths of the caller's own.
    case multiTouch
}

public enum InputScope: String, Codable, Sendable, Hashable, CaseIterable {
    case physical
    case element
}

public enum InputOutcome: String, Codable, Sendable, Hashable, CaseIterable {
    case performed
}

public enum InputResolutionMethod: String, Codable, Sendable, Hashable, CaseIterable {
    case explicitPoint
    case nativeElement
    case liveResolvedPoint
}

public struct InputActionSummary: Sendable, Hashable {
    public let kind: InputActionKind
    public let scope: InputScope
    public let application: ApplicationTarget?
    public let query: ElementQuery?
    public let point: NormalizedPoint?
    public let endPoint: NormalizedPoint?
    public let durationMilliseconds: UInt64?
    public let holdDurationMilliseconds: UInt64?
    public let key: InputKey?
    public let button: HardwareButton?
    /// Modifiers held around `key`, in `InputKeyModifier.ordered` order; nil for a bare key.
    public let modifiers: [InputKeyModifier]?
    public let textUTF8ByteCount: Int?
    /// Fingers on the screen together; nil for a single-finger or fingerless action.
    public let fingerCount: Int?

    init(
        kind: InputActionKind,
        scope: InputScope,
        application: ApplicationTarget? = nil,
        query: ElementQuery? = nil,
        point: NormalizedPoint? = nil,
        endPoint: NormalizedPoint? = nil,
        durationMilliseconds: UInt64? = nil,
        holdDurationMilliseconds: UInt64? = nil,
        key: InputKey? = nil,
        button: HardwareButton? = nil,
        modifiers: [InputKeyModifier]? = nil,
        textUTF8ByteCount: Int? = nil,
        fingerCount: Int? = nil
    ) {
        self.kind = kind
        self.scope = scope
        self.application = application
        self.query = query
        self.point = point
        self.endPoint = endPoint
        self.durationMilliseconds = durationMilliseconds
        self.holdDurationMilliseconds = holdDurationMilliseconds
        self.key = key
        self.button = button
        self.modifiers = modifiers
        self.textUTF8ByteCount = textUTF8ByteCount
        self.fingerCount = fingerCount
    }
}

extension InputAction {
    public var summary: InputActionSummary {
        switch self {
        case let .physical(action):
            switch action {
            case let .tap(point):
                InputActionSummary(kind: .tap, scope: .physical, point: point)
            case let .doubleTap(point):
                InputActionSummary(kind: .doubleTap, scope: .physical, point: point)
            case let .longPress(point, duration):
                InputActionSummary(
                    kind: .longPress,
                    scope: .physical,
                    point: point,
                    durationMilliseconds: duration.milliseconds
                )
            case let .swipe(from, to, duration):
                InputActionSummary(
                    kind: .swipe,
                    scope: .physical,
                    point: from,
                    endPoint: to,
                    durationMilliseconds: duration.milliseconds
                )
            case let .drag(from, to, holdDuration, moveDuration):
                InputActionSummary(
                    kind: .drag,
                    scope: .physical,
                    point: from,
                    endPoint: to,
                    durationMilliseconds: moveDuration.milliseconds,
                    holdDurationMilliseconds: holdDuration.milliseconds
                )
            case let .typeFocused(text):
                InputActionSummary(
                    kind: .type,
                    scope: .physical,
                    textUTF8ByteCount: text.lengthOfBytes(using: .utf8)
                )
            case let .pressKey(key, modifiers):
                InputActionSummary(
                    kind: .pressKey,
                    scope: .physical,
                    key: key,
                    modifiers: modifiers.isEmpty ? nil : InputKeyModifier.ordered(modifiers)
                )
            case .home:
                InputActionSummary(kind: .home, scope: .physical)
            case .back:
                InputActionSummary(kind: .back, scope: .physical)
            case .appSwitcher:
                InputActionSummary(kind: .appSwitcher, scope: .physical)
            case .shake:
                InputActionSummary(kind: .shake, scope: .physical)
            case let .pressButton(button, hold):
                InputActionSummary(
                    kind: .pressButton,
                    scope: .physical,
                    holdDurationMilliseconds: hold.milliseconds,
                    button: button
                )
            case let .multiTouch(gesture):
                gesture.summary
            }
        case let .element(action):
            switch action {
            case let .tap(application, query):
                InputActionSummary(
                    kind: .tap,
                    scope: .element,
                    application: application,
                    query: query
                )
            case let .doubleTap(application, query):
                InputActionSummary(
                    kind: .doubleTap,
                    scope: .element,
                    application: application,
                    query: query
                )
            case let .longPress(application, query, duration):
                InputActionSummary(
                    kind: .longPress,
                    scope: .element,
                    application: application,
                    query: query,
                    durationMilliseconds: duration.milliseconds
                )
            case let .type(application, query, text):
                InputActionSummary(
                    kind: .type,
                    scope: .element,
                    application: application,
                    query: query,
                    textUTF8ByteCount: text.lengthOfBytes(using: .utf8)
                )
            case let .fill(application, query, text):
                // Zero bytes is the clear, said explicitly rather than by omission.
                InputActionSummary(
                    kind: .fill,
                    scope: .element,
                    application: application,
                    query: query,
                    textUTF8ByteCount: text.lengthOfBytes(using: .utf8)
                )
            case let .multiTouch(application, query, gesture):
                switch gesture {
                case let .tap(fingers):
                    InputActionSummary(
                        kind: .tap, scope: .element, application: application, query: query,
                        fingerCount: fingers
                    )
                case let .pinch(_, _, fingers, duration):
                    InputActionSummary(
                        kind: .pinch, scope: .element, application: application, query: query,
                        durationMilliseconds: duration.milliseconds, fingerCount: fingers
                    )
                }
            }
        }
    }
}

public struct InputResolution: Sendable, Hashable {
    public let method: InputResolutionMethod
    public let target: ElementTarget?
    public let point: NormalizedPoint?
    public let endPoint: NormalizedPoint?
    public let frameInScreenPoints: ScreenRect?
    public let geometry: ScreenGeometry?
    /// How the element query found the element: its exact text, or the
    /// tolerant fallback. Absent for physical input.
    public let matchedBy: ElementMatchKind?

    public init(
        method: InputResolutionMethod,
        target: ElementTarget? = nil,
        point: NormalizedPoint? = nil,
        endPoint: NormalizedPoint? = nil,
        frameInScreenPoints: ScreenRect? = nil,
        geometry: ScreenGeometry? = nil,
        matchedBy: ElementMatchKind? = nil
    ) {
        self.method = method
        self.target = target
        self.point = point
        self.endPoint = endPoint
        self.frameInScreenPoints = frameInScreenPoints
        self.geometry = geometry
        self.matchedBy = matchedBy
    }

    /// The same resolution, saying how its element was found.
    public func matched(by kind: ElementMatchKind) -> InputResolution {
        InputResolution(
            method: method,
            target: target,
            point: point,
            endPoint: endPoint,
            frameInScreenPoints: frameInScreenPoints,
            geometry: geometry,
            matchedBy: kind
        )
    }
}

/// One finger the platform put on the screen while it carried out an action: the element's own
/// tap, the tap that gives a field focus before typing, the caret tap of a fill, the edge swipe of
/// Back. Whatever touches the screen is told, so the mirrors draw it and the video keeps it.
public struct PerformedTouch: Sendable, Hashable {
    public struct Point: Sendable, Hashable {
        public let x: Double
        public let y: Double
        /// Milliseconds from the finger going down.
        public let ms: UInt64

        public init(x: Double, y: Double, ms: UInt64) {
            self.x = x
            self.y = y
            self.ms = ms
        }

        public init(_ point: NormalizedPoint, ms: UInt64) {
            self.init(x: point.x, y: point.y, ms: ms)
        }
    }

    public let kind: ScreenTouchKind
    /// Upright and normalized, as every Trail coordinate.
    public let points: [Point]
    /// The finger lifts at `max(durationMilliseconds, last point)`.
    public let durationMilliseconds: UInt64
    /// When the finger went down, in milliseconds after the platform began the action.
    public let startMilliseconds: UInt64

    public init(kind: ScreenTouchKind, points: [Point], durationMilliseconds: UInt64, startMilliseconds: UInt64) {
        self.kind = kind
        self.points = points
        self.durationMilliseconds = durationMilliseconds
        self.startMilliseconds = startMilliseconds
    }

    public static func tap(at point: NormalizedPoint, startMilliseconds: UInt64 = 0) -> PerformedTouch {
        PerformedTouch(kind: .tap, points: [Point(point, ms: 0)], durationMilliseconds: 0, startMilliseconds: startMilliseconds)
    }

    public static func doubleTap(at point: NormalizedPoint, startMilliseconds: UInt64 = 0) -> PerformedTouch {
        PerformedTouch(kind: .doubleTap, points: [Point(point, ms: 0)], durationMilliseconds: 0, startMilliseconds: startMilliseconds)
    }

    public static func longPress(
        at point: NormalizedPoint,
        milliseconds: UInt64,
        startMilliseconds: UInt64 = 0
    ) -> PerformedTouch {
        PerformedTouch(
            kind: .longPress,
            points: [Point(point, ms: 0), Point(point, ms: milliseconds)],
            durationMilliseconds: milliseconds,
            startMilliseconds: startMilliseconds
        )
    }

    public static func swipe(
        from: NormalizedPoint,
        to: NormalizedPoint,
        milliseconds: UInt64,
        startMilliseconds: UInt64 = 0
    ) -> PerformedTouch {
        PerformedTouch(
            kind: .swipe,
            points: [Point(from, ms: 0), Point(to, ms: milliseconds)],
            durationMilliseconds: milliseconds,
            startMilliseconds: startMilliseconds
        )
    }
}

extension PerformedTouch {
    /// The touch a physical action makes, or nil for one that puts no finger on the screen.
    public init?(_ action: PhysicalInputAction, startMilliseconds: UInt64 = 0) {
        guard let path = ScreenTouchGesture.path(for: action) else { return nil }
        self.init(
            kind: path.kind,
            points: path.points.map { Point(x: $0.x, y: $0.y, ms: $0.ms) },
            durationMilliseconds: path.durationMilliseconds,
            startMilliseconds: startMilliseconds
        )
    }

    /// The same touch, started `milliseconds` later (a step inside a longer action).
    public func delayed(by milliseconds: UInt64) -> PerformedTouch {
        PerformedTouch(
            kind: kind,
            points: points,
            durationMilliseconds: durationMilliseconds,
            startMilliseconds: startMilliseconds &+ milliseconds
        )
    }
}

/// Collects the touches of the steps of one platform action, each step's touches shifted by when
/// that step began after the action did.
public struct PerformedTouchLog: Sendable {
    private let startedAtNanoseconds: UInt64
    public private(set) var touches: [PerformedTouch] = []

    /// `now` is a monotonic nanosecond reading, the same clock each `add` passes.
    public init(startedAtNanoseconds now: UInt64) {
        startedAtNanoseconds = now
    }

    public mutating func add(_ stepTouches: [PerformedTouch], stepStartedAtNanoseconds stepStart: UInt64) {
        let offset = (stepStart > startedAtNanoseconds ? stepStart - startedAtNanoseconds : 0) / 1_000_000
        touches += stepTouches.map { $0.delayed(by: offset) }
    }
}

public struct PlatformActionResult: Sendable, Hashable {
    public let resolution: InputResolution?
    public let resolutionNanoseconds: UInt64
    public let dispatchNanoseconds: UInt64
    /// Every finger the platform put on the screen for this action, in order. Empty for an action
    /// that never touches it (keys, typing into a focused field, hardware buttons).
    public let touches: [PerformedTouch]

    public init(
        resolution: InputResolution?,
        resolutionNanoseconds: UInt64,
        dispatchNanoseconds: UInt64,
        touches: [PerformedTouch] = []
    ) {
        self.resolution = resolution
        self.resolutionNanoseconds = resolutionNanoseconds
        self.dispatchNanoseconds = dispatchNanoseconds
        self.touches = touches
    }
}

public struct ActionTiming: Sendable, Hashable {
    public let queueNanoseconds: UInt64
    public let resolutionNanoseconds: UInt64
    public let dispatchNanoseconds: UInt64
    public let totalNanoseconds: UInt64

    public init(
        queueNanoseconds: UInt64,
        resolutionNanoseconds: UInt64,
        dispatchNanoseconds: UInt64,
        totalNanoseconds: UInt64
    ) {
        self.queueNanoseconds = queueNanoseconds
        self.resolutionNanoseconds = resolutionNanoseconds
        self.dispatchNanoseconds = dispatchNanoseconds
        self.totalNanoseconds = totalNanoseconds
    }
}

public struct ActionReceipt: Sendable, Hashable {
    public let actionID: String
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let sequence: UInt64
    public let kind: InputActionKind
    public let scope: InputScope
    public let outcome: InputOutcome
    public let action: InputActionSummary
    public let resolution: InputResolution?
    public let timing: ActionTiming
    public let synchronization: SynchronizationResult?
    /// What the field held after an element `type` or `fill` (a clear included), from the
    /// completion's final snapshot. Absent for every other kind, and when the completion did not
    /// read Perception. Reported, never judged: an input mask may format the text.
    public let typedField: TypedFieldReading?
    /// What `scrollIntoView` scrolled before the action. Absent when it was not asked.
    public internal(set) var scroll: ScrollOutcome?
    /// The device's reader when the action ran: with it on, a physical gesture was
    /// the reader's to interpret (a tap focuses). Absent on a device without a reader.
    public internal(set) var screenReader: ScreenReaderState?

    public init(
        actionID: String,
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        sequence: UInt64,
        action: InputActionSummary,
        resolution: InputResolution?,
        timing: ActionTiming,
        synchronization: SynchronizationResult? = nil,
        typedField: TypedFieldReading? = nil
    ) {
        self.actionID = actionID
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.sequence = sequence
        kind = action.kind
        scope = action.scope
        outcome = .performed
        self.action = action
        self.resolution = resolution
        self.timing = timing
        self.synchronization = synchronization
        self.typedField = typedField
    }
}

extension MultiTouchGesture {
    var summary: InputActionSummary {
        switch self {
        case let .tap(point, fingers):
            InputActionSummary(kind: .tap, scope: .physical, point: point, fingerCount: fingers)
        case let .swipe(from, to, fingers, duration):
            InputActionSummary(
                kind: .swipe, scope: .physical, point: from, endPoint: to,
                durationMilliseconds: duration.milliseconds, fingerCount: fingers
            )
        case let .pinch(center, _, _, fingers, duration):
            InputActionSummary(
                kind: .pinch, scope: .physical, point: center,
                durationMilliseconds: duration.milliseconds, fingerCount: fingers
            )
        case let .paths(from, _, duration):
            InputActionSummary(
                kind: .multiTouch, scope: .physical, point: from.first,
                durationMilliseconds: duration.milliseconds, fingerCount: from.count
            )
        }
    }
}

extension ElementInputAction {
    var isMultiTouch: Bool {
        if case .multiTouch = self { return true }
        return false
    }
}
