import Foundation

public enum AccessibilityLimits {
    public static let maximumNodeCount = 3_000
    public static let maximumDepth = 60
}

public struct AccessibilityNode: Codable, Hashable, Sendable {
    public let index: Int
    public let parentIndex: Int?
    public let depth: Int
    public let role: String?
    public let subrole: String?
    public let label: String?
    public let identifier: String?
    public let value: String?
    public let help: String?
    public let placeholder: String?
    public let roleDescription: String?
    public let frameInScreenPoints: ScreenRect?
    /// Where UIKit itself would tap to activate this element — `AXActivationPoint`. The centre of
    /// `frameInScreenPoints` is not a substitute: on a settings row the frame covers the whole row
    /// and its centre lands on the label, where a tap does nothing.
    public let activationPointInScreenPoints: ScreenPoint?
    public let enabled: Bool?
    public let focused: Bool?
    public let selected: Bool?
    public let traitsRaw: UInt64?
    public let secure: Bool
    /// `nil` = not observed; `false` is only an observation.
    public let heading: Bool?
    public let checkable: Bool?
    /// Present only when `checkable` is true.
    public let checked: Bool?

    public init(
        index: Int,
        parentIndex: Int? = nil,
        depth: Int,
        role: String? = nil,
        subrole: String? = nil,
        label: String? = nil,
        identifier: String? = nil,
        value: String? = nil,
        help: String? = nil,
        placeholder: String? = nil,
        roleDescription: String? = nil,
        frameInScreenPoints: ScreenRect? = nil,
        activationPointInScreenPoints: ScreenPoint? = nil,
        enabled: Bool? = nil,
        focused: Bool? = nil,
        selected: Bool? = nil,
        traitsRaw: UInt64? = nil,
        secure: Bool = false,
        heading: Bool? = nil,
        checkable: Bool? = nil,
        checked: Bool? = nil
    ) {
        self.index = index
        self.parentIndex = parentIndex
        self.depth = depth
        self.role = role
        self.subrole = subrole
        self.label = label
        self.identifier = identifier
        self.value = value
        self.help = help
        self.placeholder = placeholder
        self.roleDescription = roleDescription
        self.frameInScreenPoints = frameInScreenPoints
        self.activationPointInScreenPoints = activationPointInScreenPoints
        self.enabled = enabled
        self.focused = focused
        self.selected = selected
        self.traitsRaw = traitsRaw
        self.secure = secure
        self.heading = heading
        self.checkable = checkable
        self.checked = checked
    }
}

/// How much of the canonical accessibility tree a read returns.
/// A part of the screen the accessibility tree leaves out unless asked for: the
/// default is lean, the app the user acts on, on screen.
public enum AccessibilityTreeLayer: String, Codable, Hashable, Sendable, CaseIterable {
    /// The software keyboard and the rows beside it.
    case keyboard
    /// Elements whose whole branch lies past the viewport; each says which side.
    case offscreen
    /// The system's chrome over another app (the status bar).
    case system
}

public enum AccessibilityTreeDetail: String, Codable, Hashable, Sendable, CaseIterable {
    /// Empty wrapper groups collapsed and counted; no `nativeRole`, no unnamed or non-signal iOS
    /// trait bits, no geometry.
    case standard
    /// The whole hierarchy and every platform name, plus the screen geometry.
    case full
}

/// Canonical element role, the same vocabulary on iOS and Android.
public enum AccessibilityElementRole: String, Codable, Hashable, Sendable, CaseIterable {
    case application, window, group, button, link, text, textField, searchField, image
    case `switch`, checkbox, radioButton, slider, picker, progressIndicator, list, cell, tab
    case tabBar, scrollView, webView, keyboard, key, other
}

/// Frame relative to the viewport, four decimals; may fall outside 0...1 for off-screen content.
public struct AccessibilityNormalizedFrame: Codable, Hashable, Sendable {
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

public struct AccessibilityScreenSize: Codable, Hashable, Sendable {
    public let width: Double
    public let height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

/// One element of the canonical tree. `nil`, empty and default keys are left out of the JSON.
public struct AccessibilityTreeElement: Codable, Hashable, Sendable {
    public let id: String
    public let role: AccessibilityElementRole
    public let label: String?
    public let value: String?
    public let hint: String?
    public let placeholder: String?
    public let roleDescription: String?
    public let identifier: String?
    public let frame: AccessibilityNormalizedFrame?
    /// True traits only; see `AccessibilityTreeResult.observedTraits`.
    public let traits: [String]
    public let readingOrder: Int?
    /// Owning bundle identifier or package, only when it differs from the document's.
    public let applicationID: String?
    /// `detail=full` only: iOS `AXRole[/AXSubrole]`, Android class name.
    public let nativeRole: String?
    /// The `id` of the control drawn over the point that would activate this one (a button under
    /// the tab bar, a field under the keyboard): a tap here lands there. Same rule as the tap's
    /// `target_covered` refusal. Absent when nothing covers it.
    public let coveredBy: String?
    /// `above`, `below`, `left` or `right` when the `offscreen` layer keeps an element past the
    /// viewport: a tap needs a scroll first. Absent when on screen.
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

    /// This element and every descendant, in document (pre-)order.
    public var flattened: [AccessibilityTreeElement] {
        [self] + children.flatMap(\.flattened)
    }
}

public struct AccessibilityTreeFilterSummary: Codable, Hashable, Sendable {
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

/// The canonical, generic accessibility tree: nested, normalized, one trait
/// vocabulary on iOS and Android.
public struct AccessibilityTreeResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let schemaVersion: Int
    /// `ios` or `android`.
    public let platform: String
    public let applicationID: String?
    public let detail: AccessibilityTreeDetail
    public let screen: AccessibilityScreenSize
    /// A trait missing from an element is false when listed here and unknown when not.
    public let observedTraits: [String]
    public let elementCount: Int
    public let collapsedElements: Int?
    /// Elements left out because their whole branch is off screen; absent when none.
    public let offscreenElements: Int?
    /// Keyboard elements left out; absent when none.
    public let keyboardElements: Int?
    /// System chrome elements left out; absent when none.
    public let systemElements: Int?
    /// The layers kept beside the lean default; absent when none.
    public let layers: [AccessibilityTreeLayer]?
    public let filter: AccessibilityTreeFilterSummary?
    /// `node_limit`, `depth_limit` or `probe_limit`; absent when the capture is complete.
    public let truncation: String?
    /// `detail=full` only.
    public let geometry: ScreenGeometry?
    public let elements: [AccessibilityTreeElement]
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        schemaVersion: Int,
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
        elements: [AccessibilityTreeElement],
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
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
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case applicationID = "applicationId"
        case generation, schemaVersion, platform, detail, screen, observedTraits, elementCount
        case collapsedElements, offscreenElements, keyboardElements, systemElements, layers
        case filter, truncation, geometry, elements, metadata
    }

    /// Every element in document (pre-)order.
    public var flattenedElements: [AccessibilityTreeElement] {
        elements.flatMap(\.flattened)
    }
}

public struct AccessibilityHitTestResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let point: NormalizedPoint
    public let geometry: ScreenGeometry
    public let node: AccessibilityNode?
    public let metadata: ResponseMetadata

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation, point, geometry, node, metadata
    }
}

public enum AccessibilitySettingsReadMode: String, Codable, Hashable, Sendable, CaseIterable {
    case fast
    case full
}

/// Every accessibility setting key in canonical order. A device's catalog lists only the ones its
/// platform has; values are that platform's own steps (iOS `L`, Android `1.15x`), never translated.
public enum AccessibilitySettingKey: String, Codable, Hashable, Sendable, CaseIterable {
    case appearance
    case textSize = "text-size"
    case displaySize = "display-size"
    case boldText = "bold-text"
    case increaseContrast = "increase-contrast"
    case reduceMotion = "reduce-motion"
    case reduceTransparency = "reduce-transparency"
    case buttonShapes = "button-shapes"
    case invertColors = "invert-colors"
    case colorFilter = "color-filter"

    public static let catalogOrder: [Self] = [
        .appearance, .textSize, .displaySize, .boldText, .increaseContrast, .reduceMotion,
        .reduceTransparency, .buttonShapes, .invertColors, .colorFilter,
    ]

    public var isFastHostSetting: Bool {
        self == .appearance || self == .textSize || self == .increaseContrast
    }

    /// Whether `keys` is a duplicate-free subsequence of the canonical order.
    public static func isCanonical(_ keys: [Self]) -> Bool {
        var cursor = catalogOrder.startIndex
        for key in keys {
            guard let index = catalogOrder[cursor...].firstIndex(of: key) else { return false }
            cursor = index + 1
        }
        return true
    }
}

public enum AccessibilitySettingKind: String, Codable, Hashable, Sendable {
    case toggle
    case choice
}

public struct AccessibilitySettingDescriptor: Codable, Hashable, Sendable {
    public let key: AccessibilitySettingKey
    public let kind: AccessibilitySettingKind
    public let acceptedValues: [String]
    public let note: String?

    public init(
        key: AccessibilitySettingKey,
        kind: AccessibilitySettingKind,
        acceptedValues: [String],
        note: String? = nil
    ) {
        self.key = key
        self.kind = kind
        self.acceptedValues = acceptedValues
        self.note = note
    }
}

public struct AccessibilitySettingState: Codable, Hashable, Sendable {
    public let key: AccessibilitySettingKey
    public let value: String?
    public let supported: Bool
    public let reason: String?

    public init(
        key: AccessibilitySettingKey,
        value: String? = nil,
        supported: Bool,
        reason: String? = nil
    ) {
        self.key = key
        self.value = value
        self.supported = supported
        self.reason = reason
    }
}

public struct AccessibilitySettingsResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let mode: AccessibilitySettingsReadMode
    public let catalog: [AccessibilitySettingDescriptor]
    public let settings: [AccessibilitySettingState]
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        mode: AccessibilitySettingsReadMode,
        catalog: [AccessibilitySettingDescriptor],
        settings: [AccessibilitySettingState],
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.mode = mode
        self.catalog = catalog
        self.settings = settings
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation, mode, catalog, settings, metadata
    }
}

public struct AccessibilitySettingMutationResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let previous: AccessibilitySettingState
    public let current: AccessibilitySettingState
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        previous: AccessibilitySettingState,
        current: AccessibilitySettingState,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.previous = previous
        self.current = current
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation, previous, current, metadata
    }
}

/// The restart of the device's accessibility service: `recovered` says whether the
/// service answered again within the wait, `elapsedMilliseconds` how long the restart took.
public struct AccessibilityServiceRestartResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let recovered: Bool
    public let elapsedMilliseconds: Int
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        recovered: Bool,
        elapsedMilliseconds: Int,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.recovered = recovered
        self.elapsedMilliseconds = elapsedMilliseconds
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation, recovered, elapsedMilliseconds, metadata
    }
}
