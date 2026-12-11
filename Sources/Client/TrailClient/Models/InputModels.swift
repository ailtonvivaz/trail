import Foundation

/// Durations a gesture takes when the caller names none: one table, so `trail input` and the
/// MCP `tap`, `swipe` and `drag` press, swipe and drag the same way.
public enum InputDefaults {
    public static let longPressMilliseconds: UInt64 = 650
    public static let swipeMilliseconds: UInt64 = 300
    public static let dragHoldMilliseconds: UInt64 = 500
    public static let dragMoveMilliseconds: UInt64 = 500
    public static let buttonHoldMilliseconds: UInt64 = 100
}

public enum InputLimits {
    public static let maximumTextBytes = 16 * 1_024
    public static let maximumSelectorBytes = 16 * 1_024
    public static let maximumApplicationIDBytes = 255
    public static let maximumDurationMilliseconds: UInt64 = 10_000
}

public struct NormalizedPoint: Codable, Hashable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) throws {
        guard x.isFinite, y.isFinite, (0 ... 1).contains(x), (0 ... 1).contains(y) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Normalized input coordinates must be finite values in 0...1."
            )
        }
        self.x = x
        self.y = y
    }

    private enum CodingKeys: String, CodingKey {
        case x, y
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            x: container.decode(Double.self, forKey: .x),
            y: container.decode(Double.self, forKey: .y)
        )
    }
}

public struct InputDuration: Codable, Hashable, Sendable {
    public let milliseconds: UInt64

    public init(milliseconds: UInt64) throws {
        guard milliseconds <= InputLimits.maximumDurationMilliseconds else {
            throw TrailClientError(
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

public enum ApplicationTarget: Hashable, Sendable, Codable {
    case foreground
    case identifier(String)

    private enum CodingKeys: String, CodingKey { case kind, identifier }
    private enum Kind: String, Codable { case foreground, identifier }

    public init(identifier: String) throws {
        try Self.validate(identifier)
        self = .identifier(identifier)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .foreground:
            self = .foreground
        case .identifier:
            try self.init(identifier: container.decode(String.self, forKey: .identifier))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .foreground:
            try container.encode(Kind.foreground, forKey: .kind)
        case let .identifier(identifier):
            try container.encode(Kind.identifier, forKey: .kind)
            try container.encode(identifier, forKey: .identifier)
        }
    }

    static func validate(_ value: String) throws {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized == value,
              !value.isEmpty,
              value.lengthOfBytes(using: .utf8) <= InputLimits.maximumApplicationIDBytes,
              value.unicodeScalars.allSatisfy({ scalar in
                  !CharacterSet.whitespacesAndNewlines.contains(scalar)
                      && !CharacterSet.controlCharacters.contains(scalar)
              })
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Application target requires a valid application identifier."
            )
        }
    }
}

/// Every field narrows the same set (logical AND): `accessibilityIdentifier` exact, `label` exact
/// accessibility label, `value` free text (an exact identifier first, else label, title, value or
/// placeholder), `role`; `index` then picks the n-th match in document order.
public struct ElementQuery: Codable, Hashable, Sendable {
    public let value: String?
    public let label: String?
    public let accessibilityIdentifier: String?
    public let role: PerceptionRole?
    public let index: Int?
    /// The reference a snapshot gave the element: `e23`, also written `@e23`. It names that element
    /// of the last snapshot shown for the device, whatever its text or identifier.
    public let elementID: String?

    public init(
        value: String? = nil,
        label: String? = nil,
        accessibilityIdentifier: String? = nil,
        role: PerceptionRole? = nil,
        index: Int? = nil,
        elementID: String? = nil
    ) throws {
        guard value != nil || label != nil || accessibilityIdentifier != nil || role != nil
            || elementID != nil
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "An element query requires a value, label, accessibility identifier, role, or element reference."
            )
        }
        var elementID = elementID
        if let reference = elementID {
            let bare = reference.hasPrefix("@") ? String(reference.dropFirst()) : reference
            guard bare.count >= 2, bare.count <= 7, bare.first == "e", bare.dropFirst().allSatisfy(\.isNumber)
            else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "An element reference looks like e23 (or @e23), as the snapshot shows it.",
                    details: [.init(key: "field", value: "elementId")]
                )
            }
            elementID = bare
        }
        for (field, candidate) in [
            ("value", value), ("label", label), ("accessibilityIdentifier", accessibilityIdentifier),
        ] {
            guard let value = candidate else { continue }
            guard !value.isEmpty,
                  value.lengthOfBytes(using: .utf8) <= InputLimits.maximumSelectorBytes,
                  value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Element selector is empty, oversized, or contains control characters.",
                    details: [.init(key: "field", value: field)]
                )
            }
        }
        if let index, index < 0 {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Element query index must be zero or greater."
            )
        }
        self.value = value
        self.label = label
        self.accessibilityIdentifier = accessibilityIdentifier
        self.role = role
        self.index = index
        self.elementID = elementID
    }

    private enum CodingKeys: String, CodingKey {
        case value, label, accessibilityIdentifier, role, index
        case elementID = "elementId"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            value: container.decodeIfPresent(String.self, forKey: .value),
            label: container.decodeIfPresent(String.self, forKey: .label),
            accessibilityIdentifier: container.decodeIfPresent(
                String.self,
                forKey: .accessibilityIdentifier
            ),
            role: container.decodeIfPresent(PerceptionRole.self, forKey: .role),
            index: container.decodeIfPresent(Int.self, forKey: .index),
            elementID: container.decodeIfPresent(String.self, forKey: .elementID)
        )
    }
}

public enum InputKey: String, Codable, Hashable, Sendable, CaseIterable {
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

/// A modifier held around a key (`press_key`).
public enum InputKeyModifier: String, Codable, Hashable, Sendable, CaseIterable {
    case shift
    case control
    case option
    case command
}

/// A physical button on the device body.
public enum HardwareButton: String, Codable, Hashable, Sendable, CaseIterable {
    case volumeUp
    case volumeDown
    case power
    case action
    case cameraControl
}

/// One edge of a hardware button press; a `down` stays held until its `up`.
public enum HardwareButtonPhase: String, Codable, Hashable, Sendable, CaseIterable {
    case down
    case up
}

public enum PhysicalInputAction: Hashable, Sendable {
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
    case pressKey(InputKey, modifiers: Set<InputKeyModifier> = [])
    case home
    case back(bestEffort: Bool)
    case appSwitcher
    case shake
    /// A finite press: down, `hold`, up.
    case pressButton(HardwareButton, hold: InputDuration)
    /// Two to five fingers at once (one through five for `MultiTouchGesture.paths`).
    case multiTouch(MultiTouchGesture)
}

/// Several fingers on the screen at once. Mirrors the runtime's `MultiTouchGesture`; the daemon
/// resolves the finger geometry.
public enum MultiTouchGesture: Hashable, Sendable {
    /// `fingers` fingers side by side, down and up together at `point`.
    case tap(point: NormalizedPoint, fingers: Int)
    /// `fingers` fingers side by side moving together from `from` to `to`.
    case swipe(from: NormalizedPoint, to: NormalizedPoint, fingers: Int, duration: InputDuration)
    /// Fingers on a circle around `center`, its radius multiplied by `scale` (above 1 spreads) while
    /// the circle turns by `degrees` (positive is clockwise on screen). A rotation is a pinch with
    /// scale 1; at least one of the two must change.
    case pinch(center: NormalizedPoint, scale: Double, degrees: Double, fingers: Int, duration: InputDuration)
    /// Each finger from `from[i]` to `to[i]`, together, in a straight line.
    case paths(from: [NormalizedPoint], to: [NormalizedPoint], duration: InputDuration)

    public static let maximumFingers = 5
}

/// The multi-finger gestures that can aim at an element: the fingers go around its center. Mirrors
/// the runtime's `ElementMultiTouch`; a swipe has no element target.
public enum ElementMultiTouch: Hashable, Sendable {
    /// `fingers` fingers side by side tapping the element's center.
    case tap(fingers: Int)
    /// A pinch around the element's center (see `MultiTouchGesture.pinch`).
    case pinch(scale: Double, degrees: Double, fingers: Int, duration: InputDuration)
}

public enum ElementInputAction: Hashable, Sendable {
    case tap(application: ApplicationTarget, query: ElementQuery)
    case doubleTap(application: ApplicationTarget, query: ElementQuery)
    case longPress(application: ApplicationTarget, query: ElementQuery, duration: InputDuration)
    case type(application: ApplicationTarget, query: ElementQuery, text: String)
    /// Replaces the field's whole value; an empty `text` clears it. The receipt's
    /// `fillVerification` says what the field read afterwards; a field holding neither the text
    /// nor a masked form of it fails with `fill_verification_failed`.
    case fill(application: ApplicationTarget, query: ElementQuery, text: String)
    /// Several fingers around the element's center; the element resolves exactly as for `tap`.
    case multiTouch(application: ApplicationTarget, query: ElementQuery, gesture: ElementMultiTouch)
}

public enum InputAction: Hashable, Sendable {
    case physical(PhysicalInputAction)
    case element(ElementInputAction)
}

public enum InputActionKind: String, Codable, Hashable, Sendable, CaseIterable {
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
    case multiTouch
}

public enum InputScope: String, Codable, Hashable, Sendable, CaseIterable {
    case physical
    case element
}

public enum InputOutcome: String, Codable, Hashable, Sendable, CaseIterable {
    case performed
}

public enum InputResolutionMethod: String, Codable, Hashable, Sendable, CaseIterable {
    case explicitPoint
    case nativeElement
    case liveResolvedPoint
}

public struct InputActionSummary: Codable, Hashable, Sendable {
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
    /// Modifiers held around `key`, in `InputKeyModifier.allCases` order; nil for a bare key.
    public let modifiers: [InputKeyModifier]?
    public let textUTF8ByteCount: Int?
    /// Fingers on the screen together; nil for a single-finger or fingerless action.
    public let fingerCount: Int?

    public init(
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

    private enum CodingKeys: String, CodingKey {
        case kind, scope
        case application, query, point, endPoint, durationMilliseconds, holdDurationMilliseconds, key
        case button
        case modifiers
        case textUTF8ByteCount
        case fingerCount
    }
}

public struct InputResolution: Codable, Hashable, Sendable {
    public let method: InputResolutionMethod
    public let point: NormalizedPoint?
    public let endPoint: NormalizedPoint?
    public let frameInScreenPoints: ScreenRect?
    public let geometry: ScreenGeometry?
    /// How the element query found its element: exact, or the tolerant fallback.
    public let matchedBy: ElementMatchKind?

    public init(
        method: InputResolutionMethod,
        point: NormalizedPoint? = nil,
        endPoint: NormalizedPoint? = nil,
        frameInScreenPoints: ScreenRect? = nil,
        geometry: ScreenGeometry? = nil,
        matchedBy: ElementMatchKind? = nil
    ) {
        self.method = method
        self.point = point
        self.endPoint = endPoint
        self.frameInScreenPoints = frameInScreenPoints
        self.geometry = geometry
        self.matchedBy = matchedBy
    }
}

public struct ActionTiming: Codable, Hashable, Sendable {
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

/// What the field read after a `fill`.
public enum FillVerificationOutcome: String, Codable, Hashable, Sendable, CaseIterable {
    /// Exactly the requested text (an empty field for a clear).
    case matched
    /// Different, but its letters and digits are exactly the requested ones: a mask formatted it.
    case transformed
    /// The field could not be read honestly; the fill ran and nobody checked it.
    case unverifiable
}

public enum FillUnverifiableReason: String, Codable, Hashable, Sendable, CaseIterable {
    case secureField
    case unreadable
    case targetNotFound
    case indistinguishableFromPlaceholder
}

public struct FillVerification: Codable, Hashable, Sendable {
    public let outcome: FillVerificationOutcome
    /// The field as read, a showing placeholder reported as empty. Absent when unverifiable.
    public let observedValue: String?
    public let unverifiableReason: FillUnverifiableReason?
    /// How many times the fill was dispatched: 1, or 2 when the first read-back
    /// settled on a different value and the field was cleared and filled again.
    public let attempts: Int?

    public init(
        outcome: FillVerificationOutcome,
        observedValue: String? = nil,
        unverifiableReason: FillUnverifiableReason? = nil,
        attempts: Int? = nil
    ) {
        self.outcome = outcome
        self.observedValue = observedValue
        self.unverifiableReason = unverifiableReason
        self.attempts = attempts
    }
}

/// What the field held after an element `type`, read from the completion's final
/// snapshot. A secure field is recognized and never echoed.
public struct TypedFieldReading: Codable, Hashable, Sendable {
    /// The field's content, a showing placeholder reported as empty, cut to 512 characters
    /// ending in `…` when longer. Absent for a secure field.
    public let value: String?
    public let secure: Bool
    public let clipped: Bool

    public init(value: String?, secure: Bool, clipped: Bool = false) {
        self.value = value
        self.secure = secure
        self.clipped = clipped
    }
}

public struct ActionReceipt: Codable, Hashable, Sendable {
    public let actionID: String
    public let deviceID: String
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
    /// Present only for `fill`.
    public let fillVerification: FillVerification?
    /// Present only for an element `type` whose completion read Perception.
    public let typedField: TypedFieldReading?
    /// What `scrollIntoView` scrolled before the action.
    public let scroll: ScrollOutcome?
    /// The device's screen reader when the action ran. With it on, a physical
    /// gesture was the reader's to interpret: a tap focuses. Absent on a device without a reader.
    public let screenReader: ScreenReaderState?
    public let metadata: ResponseMetadata

    public init(
        actionID: String,
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        sequence: UInt64,
        kind: InputActionKind,
        scope: InputScope,
        outcome: InputOutcome,
        action: InputActionSummary,
        resolution: InputResolution?,
        timing: ActionTiming,
        synchronization: SynchronizationResult? = nil,
        fillVerification: FillVerification? = nil,
        typedField: TypedFieldReading? = nil,
        scroll: ScrollOutcome? = nil,
        screenReader: ScreenReaderState? = nil,
        metadata: ResponseMetadata
    ) {
        self.actionID = actionID
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.sequence = sequence
        self.kind = kind
        self.scope = scope
        self.outcome = outcome
        self.action = action
        self.resolution = resolution
        self.timing = timing
        self.synchronization = synchronization
        self.fillVerification = fillVerification
        self.typedField = typedField
        self.scroll = scroll
        self.screenReader = screenReader
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case actionID = "actionId"
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation, sequence, kind, scope, outcome, action, resolution, timing,
             synchronization, fillVerification, typedField, scroll, screenReader, metadata
    }
}

extension InputAction {
    func validated() throws {
        switch self {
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
                try validate(gesture)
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
                // Empty is the clear.
                guard text.lengthOfBytes(using: .utf8) <= InputLimits.maximumTextBytes else {
                    throw TrailClientError(
                        code: .invalidArgument,
                        message: "Fill text must contain 0...16384 UTF-8 bytes."
                    )
                }
            case let .multiTouch(application, _, gesture):
                try validate(application)
                switch gesture {
                case let .tap(count):
                    try requireFingers(count, in: 2 ... MultiTouchGesture.maximumFingers)
                case let .pinch(scale, degrees, count, duration):
                    try validatePinch(scale: scale, degrees: degrees, fingers: count, duration: duration)
                }
            }
        }
    }

    private func validate(_ gesture: MultiTouchGesture) throws {
        let maximum = MultiTouchGesture.maximumFingers
        let fingers: ClosedRange<Int> = 2 ... maximum
        switch gesture {
        case let .tap(_, count):
            try requireFingers(count, in: fingers)
        case let .swipe(from, to, count, duration):
            try requireFingers(count, in: fingers)
            try requireDistinct(from, to)
            try require(duration, atLeast: 50, field: "duration")
        case let .pinch(_, scale, degrees, count, duration):
            try validatePinch(scale: scale, degrees: degrees, fingers: count, duration: duration)
        case let .paths(from, to, duration):
            try requireFingers(from.count, in: 1 ... maximum)
            guard from.count == to.count else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Multi-touch paths need as many end points as start points.",
                    details: [.init(key: "field", value: "to")]
                )
            }
            try require(duration, atLeast: 50, field: "duration")
        }
    }

    private func validatePinch(scale: Double, degrees: Double, fingers: Int, duration: InputDuration) throws {
        try requireFingers(fingers, in: 2 ... MultiTouchGesture.maximumFingers)
        guard scale.isFinite, (0.1 ... 10).contains(scale) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Pinch scale must be within 0.1...10.",
                details: [.init(key: "field", value: "scale")]
            )
        }
        guard degrees.isFinite, (-720 ... 720).contains(degrees) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Pinch rotation must be within -720...720 degrees.",
                details: [.init(key: "field", value: "degrees")]
            )
        }
        guard scale != 1 || degrees != 0 else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A pinch must change the scale (not 1) or turn by a non-zero angle.",
                details: [.init(key: "field", value: "scale")]
            )
        }
        try require(duration, atLeast: 50, field: "duration")
    }

    private func requireFingers(_ count: Int, in range: ClosedRange<Int>) throws {
        guard range.contains(count) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Finger count must be within \(range.lowerBound)...\(range.upperBound).",
                details: [.init(key: "field", value: "fingers")]
            )
        }
    }

    private func validateText(_ text: String) throws {
        guard !text.isEmpty, text.lengthOfBytes(using: .utf8) <= InputLimits.maximumTextBytes else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Input text must contain 1...16384 UTF-8 bytes."
            )
        }
    }

    private func validate(_ application: ApplicationTarget) throws {
        if case let .identifier(value) = application {
            try ApplicationTarget.validate(value)
        }
    }

    private func require(_ duration: InputDuration, atLeast minimum: UInt64, field: String) throws {
        guard duration.milliseconds >= minimum else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Input duration is below the supported minimum.",
                details: [.init(key: "field", value: field)]
            )
        }
    }

    private func requireDistinct(_ from: NormalizedPoint, _ to: NormalizedPoint) throws {
        guard from != to else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Swipe and drag require distinct start and end points."
            )
        }
    }
}
