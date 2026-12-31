import Foundation

/// A part of the screen the agent snapshot leaves out unless asked for: lean by
/// default, the app on screen.
public enum PerceptionLayer: String, Codable, Hashable, Sendable, CaseIterable {
    /// The software keyboard's keys and rows.
    case keyboard
    /// Elements past the viewport, as elements with their side instead of the summary hints.
    case offscreen
}

public enum PerceptionRole: String, Codable, Hashable, Sendable, CaseIterable {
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

public enum PerceptionQuality: String, Codable, Hashable, Sendable, CaseIterable {
    case complete
    case truncated
}

/// (J9) Whether the screen has finished arriving. A `settled` wait closes only on
/// `ready`; at its timeout it answers `timedOut` with this screen. `change` ignores it.
public enum PerceptionReadiness: String, Codable, Hashable, Sendable, CaseIterable {
    case ready
    case loading
    case blank
    case transitioning
}

/// The element-shape contract a snapshot satisfies.
///
/// `canonical` elements form one pre-order tree rooted at `node-0`. `agent` elements are the flat,
/// re-indexed list projected by Trail Runtime for agent protocols: no parent links, depth zero, and
/// grounding only through `stableID`.
public enum PerceptionProjection: String, Codable, Hashable, Sendable, CaseIterable {
    case canonical
    case agent
}

public struct PerceptionElement: Codable, Hashable, Sendable {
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
    /// `nil` = not observed. Never part of `stableID` or the fingerprint.
    public let heading: Bool?
    public let checkable: Bool?
    /// Present only when `checkable` is true.
    public let checked: Bool?
    /// Only on a `window`: the owner of the system UI in that window (Android dialog
    /// package, iOS `com.apple.springboard`).
    public let systemOwner: String?
    /// The element scrolls its content. `nil` = not observed. Never part of
    /// `stableID` or the fingerprint.
    public let scrollable: Bool?
    /// Android only: the container offers a forward scroll now (down or right);
    /// `false` at the end of the list. `nil` = not observed.
    public let canScrollForward: Bool?
    /// Android only: the container offers a backward scroll now (up or left).
    public let canScrollBackward: Bool?
    /// Agent projection only: the text fields cut for display (80 characters,
    /// ending in `…`). A query may use the whole text or exactly the cut form.
    public let clippedFields: [PerceptionClippedField]?
    /// Agent projection with the `offscreen` layer: the side of the viewport the
    /// element lies past; a tap needs a scroll first.
    public let offscreen: PerceptionOffscreenSide?
    /// Agent projection: what is drawn over the control's activation point
    /// ("keyboard", "tab bar", or the cover's name). A tap now is refused.
    public let coveredBy: String?

    public init(
        elementID: String,
        stableID: String,
        parentElementID: String? = nil,
        index: Int,
        depth: Int,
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
        self.checked = checked
        self.systemOwner = systemOwner
        self.scrollable = scrollable
        self.canScrollForward = canScrollForward
        self.canScrollBackward = canScrollBackward
        self.clippedFields = clippedFields
        self.offscreen = offscreen
        self.coveredBy = coveredBy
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

/// A text field of `PerceptionElement` the agent projection may cut.
public enum PerceptionClippedField: String, Codable, Hashable, Sendable, CaseIterable {
    case platformRole
    case label
    case title
    case value
    case placeholder
}

public enum PerceptionOffscreenSide: String, Codable, Hashable, Sendable, CaseIterable {
    case above
    case below
    case left
    case right
}

/// Useful content outside the viewport on one side (agent projection). Never an
/// element and never a target: scroll toward it, then perceive again.
public struct PerceptionOffscreenHint: Codable, Hashable, Sendable {
    public let side: PerceptionOffscreenSide
    public let count: Int
    /// Up to five distinct texts in document order.
    public let labels: [String]

    public init(side: PerceptionOffscreenSide, count: Int, labels: [String]) {
        self.side = side
        self.count = count
        self.labels = labels
    }
}

public struct PerceptionSnapshot: Codable, Hashable, Sendable {
    public let snapshotID: String
    public let projection: PerceptionProjection
    public let deviceID: String
    public let applicationID: String
    public let geometry: ScreenGeometry
    public let quality: PerceptionQuality
    public let truncated: Bool
    public let truncationReason: String?
    public let externalControlHint: String?
    public let omittedElementCount: Int
    /// Whether the software keyboard is on screen; nil when the platform cannot tell.
    public let keyboardVisible: Bool?
    /// Whether the screen has finished arriving; nil when unknown.
    public let readiness: PerceptionReadiness?
    public let elements: [PerceptionElement]
    /// Agent projection only: off-screen content by side. `nil` when none.
    public let offscreen: [PerceptionOffscreenHint]?
    /// Explicit snapshot only: the application's presence when it was read.
    public let presence: ApplicationPresence?
    /// Explicit snapshot only: the device's screen reader when it was read.
    public let screenReader: ScreenReaderState?
    public let sessionID: String
    public let generation: UInt64
    public let mutationSequence: UInt64
    public let capturedAtMonotonicNanoseconds: UInt64
    public let semanticFingerprint: String
    public let metadata: ResponseMetadata

    public init(
        snapshotID: String,
        projection: PerceptionProjection = .canonical,
        deviceID: String,
        applicationID: String,
        geometry: ScreenGeometry,
        quality: PerceptionQuality,
        truncated: Bool,
        truncationReason: String? = nil,
        externalControlHint: String? = nil,
        omittedElementCount: Int = 0,
        keyboardVisible: Bool? = nil,
        readiness: PerceptionReadiness? = nil,
        elements: [PerceptionElement],
        offscreen: [PerceptionOffscreenHint]? = nil,
        presence: ApplicationPresence? = nil,
        screenReader: ScreenReaderState? = nil,
        sessionID: String,
        generation: UInt64,
        mutationSequence: UInt64,
        capturedAtMonotonicNanoseconds: UInt64,
        semanticFingerprint: String,
        metadata: ResponseMetadata
    ) {
        self.snapshotID = snapshotID
        self.projection = projection
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.geometry = geometry
        self.quality = quality
        self.truncated = truncated
        self.truncationReason = truncationReason
        self.externalControlHint = externalControlHint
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
        self.metadata = metadata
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
        case externalControlHint
        case omittedElementCount
        case keyboardVisible
        case readiness
        case elements
        case offscreen
        case presence
        case screenReader
        case sessionID = "sessionId"
        case generation
        case mutationSequence
        case capturedAtMonotonicNanoseconds
        case semanticFingerprint
        case metadata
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
