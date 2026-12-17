import Foundation

public enum PerceptionLimits {
    public static let maximumNodes = 10_000
    public static let maximumApplicationIDBytes = 255
    public static let maximumPlatformRoleBytes = 255
    public static let maximumTextBytes = 16 * 1_024
}

public enum PerceptionRole: String, Codable, Sendable, Hashable, CaseIterable {
    case application
    case window
    case button
    case text
    case textField
    case secureTextField
    case textArea
    case `switch`
    case slider
    case link
    case image
    case list
    case listItem
    case scrollView
    case navigationBar
    case tabBar
    case tab
    case searchField
    case picker
    case progressIndicator
    case keyboard
    case key
    case menu
    case menuItem
    case other
}

public enum PerceptionQuality: String, Codable, Sendable, Hashable, CaseIterable {
    case complete
    case truncated
}

/// The element-shape contract a snapshot satisfies.
///
/// `canonical` elements form one pre-order tree rooted at `node-0`. `agent` elements are the flat,
/// re-indexed list produced by `AgentPerceptionProjector`: no parent links, depth zero, and grounding
/// only through `stableId`.
public enum PerceptionProjection: String, Codable, Sendable, Hashable, CaseIterable {
    case canonical
    case agent
}

public struct PerceptionRequest: Codable, Sendable, Hashable {
    public let applicationID: String

    public init(applicationID: String) throws {
        let normalized = applicationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized == applicationID,
              !normalized.isEmpty,
              normalized.lengthOfBytes(using: .utf8) <= PerceptionLimits.maximumApplicationIDBytes,
              normalized.unicodeScalars.allSatisfy({ scalar in
                  !CharacterSet.whitespacesAndNewlines.contains(scalar)
                      && !CharacterSet.controlCharacters.contains(scalar)
              })
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Perception requires a valid application identifier."
            )
        }
        self.applicationID = normalized
    }

    private enum CodingKeys: String, CodingKey {
        case applicationID = "applicationId"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(applicationID: container.decode(String.self, forKey: .applicationID))
    }
}

public struct PlatformPerceptionNode: Sendable, Hashable {
    public let index: Int
    public let parentIndex: Int?
    public let role: PerceptionRole
    public let platformRole: String
    public let accessibilityIdentifier: String?
    public let label: String?
    public let title: String?
    public let value: String?
    public let placeholder: String?
    public let frameInScreenPoints: ScreenRect
    public let enabled: Bool
    public let focused: Bool?
    public let selected: Bool?
    /// Heading and check state as the platform reports them; `nil` = not observed. They never
    /// enter `stableId` or sibling identity, so a runner that starts observing them cannot
    /// invalidate a saved identity. `checked` is state and enters the snapshot fingerprint like
    /// `selected` (a switch tap must read as a change); `heading`/`checkable` stay out of it.
    public let heading: Bool?
    public let checkable: Bool?
    /// Present only on a checkable node.
    public let checked: Bool?
    /// Owner of a system surface drawn over the application (Android: the dialog's package; iOS:
    /// `com.apple.springboard`). Only on a `window` node: that window's subtree is the system UI,
    /// ordinary elements the agent reads and targets like the app's own. Descriptive only, like the
    /// semantic flags: never part of identity.
    public let systemOwner: String?
    /// Scroll semantics as the platform reports them (J3); `nil` = not observed.
    /// Android: `AccessibilityNodeInfo.isScrollable` and whether `ACTION_SCROLL_FORWARD` /
    /// `ACTION_SCROLL_BACKWARD` are offered now (the end of a list drops the action). iOS: only
    /// `scrollable` (an `AXScrollArea`), never `canScroll*`. Descriptive like the semantic flags:
    /// never part of `stableId` nor the fingerprint (a scroll already moves frames).
    public let scrollable: Bool?
    public let canScrollForward: Bool?
    public let canScrollBackward: Bool?
    /// Where the platform itself would activate the element. Input uses it; it is not part of
    /// the public snapshot, the fingerprint or `stableId`.
    public let activationPointInScreenPoints: ScreenPoint?
    /// Accessibility help used to recognize text that the platform folds into this control.
    public let accessibilityHint: ElementAccessibilityHint?

    public init(
        index: Int,
        parentIndex: Int?,
        role: PerceptionRole,
        platformRole: String,
        accessibilityIdentifier: String? = nil,
        label: String? = nil,
        title: String? = nil,
        value: String? = nil,
        placeholder: String? = nil,
        frameInScreenPoints: ScreenRect,
        enabled: Bool,
        focused: Bool? = nil,
        selected: Bool? = nil,
        heading: Bool? = nil,
        checkable: Bool? = nil,
        checked: Bool? = nil,
        systemOwner: String? = nil,
        scrollable: Bool? = nil,
        canScrollForward: Bool? = nil,
        canScrollBackward: Bool? = nil,
        activationPointInScreenPoints: ScreenPoint? = nil,
        accessibilityHint: ElementAccessibilityHint? = nil
    ) {
        self.index = index
        self.parentIndex = parentIndex
        self.role = role
        self.platformRole = platformRole
        self.accessibilityIdentifier = accessibilityIdentifier
        self.label = label
        self.title = title
        self.value = value
        self.placeholder = placeholder
        self.frameInScreenPoints = frameInScreenPoints
        self.enabled = enabled
        self.focused = focused
        self.selected = selected
        self.heading = heading
        self.checkable = checkable
        self.checked = checkable == true ? checked : nil
        self.systemOwner = role == .window ? systemOwner : nil
        self.scrollable = scrollable
        self.canScrollForward = canScrollForward
        self.canScrollBackward = canScrollBackward
        self.activationPointInScreenPoints = ScreenPoint.activation(activationPointInScreenPoints, in: frameInScreenPoints)
        self.accessibilityHint = accessibilityHint
    }
}

public struct PlatformPerceptionObservation: Sendable, Hashable {
    public let applicationID: String
    public let geometry: ScreenGeometry
    public let nodes: [PlatformPerceptionNode]
    public let truncated: Bool
    public let truncationReason: String?
    /// Whether the software keyboard is on screen; `nil` when the platform cannot tell.
    public let keyboardVisible: Bool?

    public init(
        applicationID: String,
        geometry: ScreenGeometry,
        nodes: [PlatformPerceptionNode],
        truncated: Bool = false,
        truncationReason: String? = nil,
        keyboardVisible: Bool? = nil
    ) {
        self.applicationID = applicationID
        self.geometry = geometry
        self.nodes = nodes
        self.truncated = truncated
        self.truncationReason = truncationReason
        self.keyboardVisible = keyboardVisible
    }
}

public struct PerceptionElement: Encodable, Sendable, Hashable {
    public let elementID: String
    public let stableID: String
    public let parentElementID: String?
    public let index: Int
    public let depth: Int
    public let role: PerceptionRole
    public let platformRole: String
    public let accessibilityIdentifier: String?
    public let label: String?
    public let title: String?
    public let value: String?
    public let placeholder: String?
    public let frameInScreenPoints: ScreenRect
    public let enabled: Bool
    public let focused: Bool?
    public let selected: Bool?
    public let heading: Bool?
    public let checkable: Bool?
    public let checked: Bool?
    /// See `PlatformPerceptionNode.systemOwner`.
    public let systemOwner: String?
    /// See `PlatformPerceptionNode.scrollable`.
    public let scrollable: Bool?
    public let canScrollForward: Bool?
    public let canScrollBackward: Bool?
    /// Carried for input grounding only; never encoded (see `CodingKeys`).
    let activationPointInScreenPoints: ScreenPoint?
    /// Input grounding metadata, excluded from encoded snapshots and element identity.
    let accessibilityHint: ElementAccessibilityHint?
    /// Agent projection only: the text fields it cut for display (`AgentTextClip`). The canonical
    /// snapshot never cuts, so this is always `nil` there.
    public let clippedFields: [PerceptionClippedField]?
    /// Agent projection with the `offscreen` layer only: the side of the viewport the element lies
    /// past. It is there, but a tap needs a scroll first.
    public let offscreen: PerceptionOffscreenSide?
    /// Agent projection only: what is drawn over the control's activation point ("keyboard",
    /// "tab bar", or the cover's name). A tap now would land there (the tap refuses it).
    public let coveredBy: String?

    init(
        elementID: String,
        stableID: String,
        parentElementID: String?,
        index: Int,
        depth: Int,
        role: PerceptionRole,
        platformRole: String,
        accessibilityIdentifier: String?,
        label: String?,
        title: String?,
        value: String?,
        placeholder: String?,
        frameInScreenPoints: ScreenRect,
        enabled: Bool,
        focused: Bool?,
        selected: Bool?,
        heading: Bool? = nil,
        checkable: Bool? = nil,
        checked: Bool? = nil,
        systemOwner: String? = nil,
        scrollable: Bool? = nil,
        canScrollForward: Bool? = nil,
        canScrollBackward: Bool? = nil,
        activationPointInScreenPoints: ScreenPoint? = nil,
        clippedFields: [PerceptionClippedField]? = nil,
        offscreen: PerceptionOffscreenSide? = nil,
        coveredBy: String? = nil
    ) {
        self.elementID = elementID
        self.stableID = stableID
        self.parentElementID = parentElementID
        self.index = index
        self.depth = depth
        self.role = role
        self.platformRole = platformRole
        self.accessibilityIdentifier = accessibilityIdentifier
        self.label = label
        self.title = title
        self.value = value
        self.placeholder = placeholder
        self.frameInScreenPoints = frameInScreenPoints
        self.enabled = enabled
        self.focused = focused
        self.selected = selected
        self.heading = heading
        self.checkable = checkable
        self.checked = checkable == true ? checked : nil
        self.systemOwner = role == .window ? systemOwner : nil
        self.scrollable = scrollable
        self.canScrollForward = canScrollForward
        self.canScrollBackward = canScrollBackward
        self.activationPointInScreenPoints = ScreenPoint.activation(activationPointInScreenPoints, in: frameInScreenPoints)
        accessibilityHint = nil
        self.clippedFields = clippedFields
        self.offscreen = offscreen
        self.coveredBy = coveredBy
    }

    init(node: PlatformPerceptionNode, depth: Int, stableID: String) {
        elementID = "node-\(node.index)"
        self.stableID = stableID
        parentElementID = node.parentIndex.map { "node-\($0)" }
        index = node.index
        self.depth = depth
        role = node.role
        platformRole = node.platformRole
        accessibilityIdentifier = node.accessibilityIdentifier
        label = node.label
        title = node.title
        value = node.value
        placeholder = node.placeholder
        frameInScreenPoints = node.frameInScreenPoints
        enabled = node.enabled
        focused = node.focused
        selected = node.selected
        heading = node.heading
        checkable = node.checkable
        checked = node.checked
        systemOwner = node.systemOwner
        scrollable = node.scrollable
        canScrollForward = node.canScrollForward
        canScrollBackward = node.canScrollBackward
        activationPointInScreenPoints = node.activationPointInScreenPoints
        accessibilityHint = node.accessibilityHint
        clippedFields = nil
        offscreen = nil
        coveredBy = nil
    }

    private enum CodingKeys: String, CodingKey {
        case elementID = "elementId"
        case stableID = "stableId"
        case parentElementID = "parentElementId"
        case index
        case depth
        case role
        case platformRole
        case accessibilityIdentifier
        case label
        case title
        case value
        case placeholder
        case frameInScreenPoints
        case enabled
        case focused
        case selected
        case heading
        case checkable
        case checked
        case systemOwner
        case scrollable
        case canScrollForward
        case canScrollBackward
        case clippedFields
        case offscreen
        case coveredBy
    }
}

/// A part of the screen the agent projection leaves out unless asked for: the projection is lean by default.
public enum PerceptionLayer: String, Codable, Sendable, Hashable, CaseIterable {
    /// The software keyboard's keys and rows.
    case keyboard
    /// Elements past the viewport, as elements with their side instead of a summary line.
    case offscreen
}

/// A text field of `PerceptionElement` the agent projection may cut.
public enum PerceptionClippedField: String, Codable, Sendable, Hashable, CaseIterable {
    case platformRole
    case label
    case title
    case value
    case placeholder
}

/// Side of the viewport an off-screen element lies on, by its center.
public enum PerceptionOffscreenSide: String, Codable, Sendable, Hashable, CaseIterable {
    case above
    case below
    case left
    case right
}

/// Content scrolled out of the viewport, summarized for the agent: never an element, never a
/// target — a nudge to scroll toward it.
public struct PerceptionOffscreenHint: Codable, Sendable, Hashable {
    public let side: PerceptionOffscreenSide
    /// Distinct useful elements on that side (texts, plus interactive elements without text).
    public let count: Int
    /// Up to `AgentPerceptionProjector.maximumOffscreenLabels` distinct texts, in document order,
    /// cut like element text.
    public let labels: [String]

    public init(side: PerceptionOffscreenSide, count: Int, labels: [String]) {
        self.side = side
        self.count = count
        self.labels = labels
    }
}

public struct PerceptionSnapshot: Encodable, Sendable, Hashable {
    public let snapshotID: String
    public let projection: PerceptionProjection
    public let deviceID: DeviceID
    public let applicationID: String
    public let geometry: ScreenGeometry
    public let quality: PerceptionQuality
    public let truncated: Bool
    public let truncationReason: String?
    public let omittedElementCount: Int
    /// Whether the software keyboard is on screen; `nil` when the platform cannot tell. iOS says
    /// so because per-element focus is only proven for text fields. In the agent projection its
    /// keys never enter `elements` (they would spend the element budget on letters): type with
    /// `type`/`pressKey`.
    public let keyboardVisible: Bool?
    /// Whether the screen has finished arriving (J9): a `settled` wait closes only on `ready`.
    public let readiness: PerceptionReadiness
    public let elements: [PerceptionElement]
    /// Agent projection only: useful content outside the viewport, by side. `nil` when none.
    public let offscreen: [PerceptionOffscreenHint]?
    /// The application's presence when an explicit snapshot read it (B8 asks before reading);
    /// `nil` on snapshots taken inside an action or a wait. Mapped to the wire by hand.
    public let presence: ApplicationPresence?
    /// The device's screen reader when an explicit snapshot read it; `nil` inside an
    /// action or a wait, on a platform without a reader, or when the read failed.
    public let screenReader: ScreenReaderState?
    public let sessionID: String
    public let generation: UInt64
    public let mutationSequence: UInt64
    public let capturedAtMonotonicNanoseconds: UInt64
    public let semanticFingerprint: String

    init(
        snapshotID: String,
        projection: PerceptionProjection = .canonical,
        deviceID: DeviceID,
        applicationID: String,
        geometry: ScreenGeometry,
        quality: PerceptionQuality,
        truncated: Bool,
        truncationReason: String?,
        omittedElementCount: Int = 0,
        keyboardVisible: Bool? = nil,
        readiness: PerceptionReadiness = .ready,
        elements: [PerceptionElement],
        offscreen: [PerceptionOffscreenHint]? = nil,
        presence: ApplicationPresence? = nil,
        screenReader: ScreenReaderState? = nil,
        sessionID: String,
        generation: UInt64,
        mutationSequence: UInt64,
        capturedAtMonotonicNanoseconds: UInt64,
        semanticFingerprint: String
    ) {
        self.snapshotID = snapshotID
        self.projection = projection
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.geometry = geometry
        self.quality = quality
        self.truncated = truncated
        self.truncationReason = truncationReason
        self.omittedElementCount = omittedElementCount
        self.keyboardVisible = keyboardVisible
        self.readiness = readiness
        self.elements = elements
        self.offscreen = offscreen
        self.presence = presence
        self.screenReader = screenReader
        self.sessionID = sessionID
        self.generation = generation
        self.mutationSequence = mutationSequence
        self.capturedAtMonotonicNanoseconds = capturedAtMonotonicNanoseconds
        self.semanticFingerprint = semanticFingerprint
    }

    private enum CodingKeys: String, CodingKey {
        case snapshotID = "snapshotId"
        case projection
        case deviceID = "deviceId"
        case applicationID = "applicationId"
        case geometry
        case quality
        case truncated
        case truncationReason
        case omittedElementCount
        case keyboardVisible
        case readiness
        case elements
        case offscreen
        case sessionID = "sessionId"
        case generation
        case mutationSequence
        case capturedAtMonotonicNanoseconds
        case semanticFingerprint
    }

    /// This snapshot, read while the application had `presence` and the device's reader was
    /// `screenReader`.
    func reading(presence: ApplicationPresence?, screenReader: ScreenReaderState?) -> PerceptionSnapshot {
        PerceptionSnapshot(
            snapshotID: snapshotID,
            projection: projection,
            deviceID: deviceID,
            applicationID: applicationID,
            geometry: geometry,
            quality: quality,
            truncated: truncated,
            truncationReason: truncationReason,
            omittedElementCount: omittedElementCount,
            keyboardVisible: keyboardVisible,
            readiness: readiness,
            elements: elements,
            offscreen: offscreen,
            presence: presence,
            screenReader: screenReader,
            sessionID: sessionID,
            generation: generation,
            mutationSequence: mutationSequence,
            capturedAtMonotonicNanoseconds: capturedAtMonotonicNanoseconds,
            semanticFingerprint: semanticFingerprint
        )
    }

    public var reference: ObservationReference {
        ObservationReference(
            snapshotID: snapshotID,
            deviceID: deviceID,
            applicationID: applicationID,
            sessionID: sessionID,
            generation: generation,
            mutationSequence: mutationSequence,
            semanticFingerprint: semanticFingerprint
        )
    }
}
import Foundation

extension ScreenPoint {
    /// A platform's activation point, when it is a point of the element. Some report one that is
    /// not (a React Native text field answers `(0, 0)` while it is being edited): that point lies in
    /// whatever is drawn at the screen's corner, and a tap there would be refused as covered by a bar
    /// the element never touches. Such a point is no activation point, and input touches the centre of
    /// the frame, as it does where the platform reports none.
    static func activation(_ point: ScreenPoint?, in frame: ScreenRect) -> ScreenPoint? {
        guard let point else { return nil }
        let slack = TapHitTest.frameTolerance
        guard point.x < frame.x - slack || point.x > frame.x + frame.width + slack
            || point.y < frame.y - slack || point.y > frame.y + frame.height + slack
        else { return point }
        guard !frame.isEmpty else { return nil }
        return try? ScreenPoint(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2)
    }
}
