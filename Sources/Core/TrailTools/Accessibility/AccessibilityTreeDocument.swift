import Foundation
import TrailRuntime

/// How much of the canonical accessibility tree a read returns.
///
/// `standard` is for accessibility consumers that read meaning: empty wrapper groups are collapsed
/// (and counted), unnamed and non-signal iOS trait bits and `nativeRole` are left out. `full` keeps
/// the whole hierarchy and every platform name, and adds the screen geometry.
public enum AccessibilityTreeDetail: String, Codable, Sendable, Hashable, CaseIterable {
    case standard
    case full
}

/// A part of the screen the tree leaves out unless asked for (the default is lean: the app the user
/// acts on, since these are rarely needed).
public enum AccessibilityTreeLayer: String, Codable, Sendable, Hashable, CaseIterable {
    /// The software keyboard: its container, keys and the rows beside it.
    case keyboard
    /// Elements whose whole branch is off screen (iOS vends scrolled-away content).
    case offscreen
    /// The system's own chrome over another app: the status bar (SpringBoard on iOS, SystemUI on
    /// Android). A system alert in front is the frontmost application and always shows.
    case system
}

public struct AccessibilityTreeOptions: Hashable, Sendable {
    /// `detail=standard`, the lean default: no keyboard, nothing off screen, no system chrome.
    public static let standard = AccessibilityTreeOptions(uncheckedDetail: .standard)

    public let detail: AccessibilityTreeDetail
    /// Keep only elements owned by this bundle identifier or package; `nil` keeps the whole screen.
    public let applicationID: String?
    /// The layers to keep beside the lean default.
    public let layers: Set<AccessibilityTreeLayer>

    public init(
        detail: AccessibilityTreeDetail = .standard,
        applicationID: String? = nil,
        layers: Set<AccessibilityTreeLayer> = []
    ) throws {
        if let applicationID {
            guard !applicationID.isEmpty,
                  applicationID.utf8.count <= PerceptionLimits.maximumApplicationIDBytes
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Accessibility tree application filter must be a non-empty identifier."
                )
            }
        }
        self.detail = detail
        self.applicationID = applicationID
        self.layers = layers
    }

    private init(uncheckedDetail detail: AccessibilityTreeDetail) {
        self.detail = detail
        self.applicationID = nil
        self.layers = []
    }
}

/// Canonical element role, the same vocabulary on iOS and Android.
///
/// Separate from `PerceptionRole` on purpose: the accessibility tree describes what the screen
/// reader exposes and never borrows Perception's identity or vocabulary.
public enum AccessibilityElementRole: String, Codable, Sendable, Hashable, CaseIterable {
    case application
    case window
    case group
    case button
    case link
    case text
    case textField
    case searchField
    case image
    case `switch`
    case checkbox
    case radioButton
    case slider
    case picker
    case progressIndicator
    case list
    case cell
    case tab
    case tabBar
    case scrollView
    case webView
    case keyboard
    case key
    case other
}

/// Element frame relative to the viewport (`ScreenGeometry.viewportInScreenPoints`), rounded to
/// four decimals. An element partly off screen keeps its real extent, so a value can fall outside
/// `0...1`; that is information (scroll content), not an error.
public struct AccessibilityNormalizedFrame: Codable, Sendable, Hashable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct AccessibilityScreenSize: Codable, Sendable, Hashable {
    /// Viewport size in screen points.
    public let width: Double
    public let height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

/// One element of the canonical tree. Keys that are `nil`, empty or default are left out.
public struct AccessibilityTreeElement: Codable, Sendable, Hashable {
    /// `e<index>`: the element's position in the source pre-order, the same in every detail level
    /// and filter of one capture, so two reads of one generation can be correlated.
    public let id: String
    public let role: AccessibilityElementRole
    public let label: String?
    public let value: String?
    public let hint: String?
    public let placeholder: String?
    public let roleDescription: String?
    public let identifier: String?
    public let frame: AccessibilityNormalizedFrame?
    public let traits: [String]
    /// 1-based position in the screen reader's linear order; only on elements the reader stops at.
    public let readingOrder: Int?
    /// Owning bundle identifier or package, only when it differs from the document's.
    public let applicationID: String?
    /// The platform's own role: iOS `AXRole[/AXSubrole]`, Android class name. `detail=full` only.
    public let nativeRole: String?
    /// The `id` of the control drawn over the point that would activate this one (a button under
    /// the tab bar, a field under the keyboard): a tap here lands there. Same rule as the tap's
    /// `covered` refusal. A cover the document leaves out is named by its layer: `keyboard`,
    /// `system` or `offscreen`. Absent when nothing covers it.
    public let coveredBy: String?
    /// The side of the viewport the element lies past, when the `offscreen` layer keeps it: it is
    /// in the tree but a tap needs a scroll first. Absent when on screen.
    public let offscreen: String?
    public let children: [AccessibilityTreeElement]

    public init(
        id: String,
        role: AccessibilityElementRole,
        label: String? = nil,
        value: String? = nil,
        hint: String? = nil,
        placeholder: String? = nil,
        roleDescription: String? = nil,
        identifier: String? = nil,
        frame: AccessibilityNormalizedFrame? = nil,
        traits: [String] = [],
        readingOrder: Int? = nil,
        applicationID: String? = nil,
        nativeRole: String? = nil,
        coveredBy: String? = nil,
        offscreen: String? = nil,
        children: [AccessibilityTreeElement] = []
    ) {
        self.id = id
        self.role = role
        self.label = label
        self.value = value
        self.hint = hint
        self.placeholder = placeholder
        self.roleDescription = roleDescription
        self.identifier = identifier
        self.frame = frame
        self.traits = traits
        self.readingOrder = readingOrder
        self.applicationID = applicationID
        self.nativeRole = nativeRole
        self.coveredBy = coveredBy
        self.offscreen = offscreen
        self.children = children
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, label, value, hint, placeholder, roleDescription, identifier, frame, traits
        case readingOrder, nativeRole, coveredBy, offscreen, children
        case applicationID = "applicationId"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        role = try container.decode(AccessibilityElementRole.self, forKey: .role)
        label = try container.decodeIfPresent(String.self, forKey: .label)
        value = try container.decodeIfPresent(String.self, forKey: .value)
        hint = try container.decodeIfPresent(String.self, forKey: .hint)
        placeholder = try container.decodeIfPresent(String.self, forKey: .placeholder)
        roleDescription = try container.decodeIfPresent(String.self, forKey: .roleDescription)
        identifier = try container.decodeIfPresent(String.self, forKey: .identifier)
        frame = try container.decodeIfPresent(AccessibilityNormalizedFrame.self, forKey: .frame)
        traits = try container.decodeIfPresent([String].self, forKey: .traits) ?? []
        readingOrder = try container.decodeIfPresent(Int.self, forKey: .readingOrder)
        applicationID = try container.decodeIfPresent(String.self, forKey: .applicationID)
        nativeRole = try container.decodeIfPresent(String.self, forKey: .nativeRole)
        coveredBy = try container.decodeIfPresent(String.self, forKey: .coveredBy)
        offscreen = try container.decodeIfPresent(String.self, forKey: .offscreen)
        children = try container.decodeIfPresent(
            [AccessibilityTreeElement].self,
            forKey: .children
        ) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(role, forKey: .role)
        try container.encodeIfPresent(label, forKey: .label)
        try container.encodeIfPresent(value, forKey: .value)
        try container.encodeIfPresent(hint, forKey: .hint)
        try container.encodeIfPresent(placeholder, forKey: .placeholder)
        try container.encodeIfPresent(roleDescription, forKey: .roleDescription)
        try container.encodeIfPresent(identifier, forKey: .identifier)
        try container.encodeIfPresent(frame, forKey: .frame)
        if !traits.isEmpty { try container.encode(traits, forKey: .traits) }
        try container.encodeIfPresent(readingOrder, forKey: .readingOrder)
        try container.encodeIfPresent(applicationID, forKey: .applicationID)
        try container.encodeIfPresent(nativeRole, forKey: .nativeRole)
        try container.encodeIfPresent(coveredBy, forKey: .coveredBy)
        try container.encodeIfPresent(offscreen, forKey: .offscreen)
        if !children.isEmpty { try container.encode(children, forKey: .children) }
    }
}

/// The canonical, generic accessibility tree: nested, normalized, the same on iOS and Android.
///
public struct AccessibilityTreeDocument: Codable, Sendable, Hashable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    /// `ios` or `android`.
    public let platform: String
    /// The frontmost application (bundle identifier or package), when the source names it.
    public let applicationID: String?
    public let detail: AccessibilityTreeDetail
    public let screen: AccessibilityScreenSize
    /// Traits the source could observe on this capture; see `AccessibilityTraitVocabulary`.
    public let observedTraits: [String]
    /// Elements in the document, at every depth.
    public let elementCount: Int
    /// Empty wrapper groups `standard` removed (their children moved up). Absent when none.
    public let collapsedElements: Int?
    /// Elements left out because their whole branch is off screen (center outside the viewport,
    /// 1% tolerance; iOS vends scrolled-away list content). The `offscreen` layer keeps them.
    /// Absent when none.
    public let offscreenElements: Int?
    /// Elements of the keyboard left out (the `keyboard` layer keeps them). Absent when none.
    public let keyboardElements: Int?
    /// Elements of the system chrome left out (the `system` layer keeps them). Absent when none.
    public let systemElements: Int?
    /// The layers this document keeps beside the lean default; absent when none.
    public let layers: [AccessibilityTreeLayer]?
    /// The application filter applied and how many elements it removed. Absent without a filter.
    public let filter: AccessibilityTreeFilterSummary?
    /// Why the source stopped early (`node_limit`, `depth_limit`, `probe_limit`). Absent when the
    /// capture is complete.
    public let truncation: String?
    /// Trail screen geometry, `detail=full` only (Desktop overlays need origin and orientation).
    public let geometry: ScreenGeometry?
    public let elements: [AccessibilityTreeElement]

    public init(
        schemaVersion: Int = AccessibilityTreeDocument.currentSchemaVersion,
        platform: String,
        applicationID: String?,
        detail: AccessibilityTreeDetail,
        screen: AccessibilityScreenSize,
        observedTraits: [String],
        elementCount: Int,
        collapsedElements: Int?,
        offscreenElements: Int? = nil,
        keyboardElements: Int? = nil,
        systemElements: Int? = nil,
        layers: [AccessibilityTreeLayer]? = nil,
        filter: AccessibilityTreeFilterSummary?,
        truncation: String?,
        geometry: ScreenGeometry?,
        elements: [AccessibilityTreeElement]
    ) {
        self.schemaVersion = schemaVersion
        self.platform = platform
        self.applicationID = applicationID
        self.detail = detail
        self.screen = screen
        self.observedTraits = observedTraits
        self.elementCount = elementCount
        self.collapsedElements = collapsedElements
        self.offscreenElements = offscreenElements
        self.keyboardElements = keyboardElements
        self.systemElements = systemElements
        self.layers = layers
        self.filter = filter
        self.truncation = truncation
        self.geometry = geometry
        self.elements = elements
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, platform, detail, screen, observedTraits, elementCount
        case collapsedElements, offscreenElements, keyboardElements, systemElements, layers
        case filter, truncation, geometry, elements
        case applicationID = "applicationId"
    }
}

public struct AccessibilityTreeFilterSummary: Codable, Sendable, Hashable {
    public let applicationID: String
    public let excludedElements: Int

    public init(applicationID: String, excludedElements: Int) {
        self.applicationID = applicationID
        self.excludedElements = excludedElements
    }

    private enum CodingKeys: String, CodingKey {
        case applicationID = "applicationId"
        case excludedElements
    }
}
