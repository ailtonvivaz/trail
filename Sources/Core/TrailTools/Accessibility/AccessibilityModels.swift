import Foundation
import TrailRuntime

public enum AccessibilityLimits {
    public static let maximumNodeCount = 3_000
    public static let maximumDepth = 60
    public static let secureTextFieldTraitBit: UInt64 = 1 << 24
    /// `UIAccessibilityTraitHeader`. Printed from the iOS SDK (Xcode 27.2, 65536) and proven in
    /// controlled AXPTranslator captures on Xcode 26.2 (`DesktopIOSAccessibilityTraits`).
    public static let headerTraitBit: UInt64 = 1 << 16
    /// `UIAccessibilityTraitToggleButton` (iOS 17+). Printed from the iOS SDK (Xcode 27.2,
    /// 9007199254740992) and proven in the same AXPTranslator captures as `headerTraitBit`.
    public static let toggleButtonTraitBit: UInt64 = 1 << 53
}

/// One VoiceOver-facing accessibility element as observed from AccessibilityPlatformTranslation.
///
/// Nodes are emitted in platform pre-order. `parentIndex` and `depth` preserve the declared AX
/// hierarchy without borrowing Perception's identity, fingerprint or role vocabulary.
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
    /// Where UIKit itself would tap to activate this element. The centre of `frameInScreenPoints`
    /// is not a substitute: on a settings row the frame covers the whole row and its centre lands
    /// on the label, where a tap does nothing. `nil` when the element exposes no activation point.
    public let activationPointInScreenPoints: ScreenPoint?
    public let enabled: Bool?
    public let focused: Bool?
    public let selected: Bool?
    public let traitsRaw: UInt64?
    public let secure: Bool
    /// Semantic flags read from the platform. `nil` means the source did not observe them (old
    /// Android, an iOS node without traits); `false` is only ever an observation. They describe
    /// the element and never take part in any identity.
    public let heading: Bool?
    public let checkable: Bool?
    /// Present only on a checkable node.
    public let checked: Bool?
    /// Bundle identifier or package that owns the element (iOS: the AX element's process; Android:
    /// `AccessibilityNodeInfo.packageName`). `nil` when the source did not name it.
    public private(set) var applicationID: String?
    /// The platform's own class or role name when it is not already `role`/`subrole` (Android
    /// class name). The canonical tree shows it as `nativeRole` in `detail=full`.
    public let nativeRole: String?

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
        checked: Bool? = nil,
        applicationID: String? = nil,
        nativeRole: String? = nil
    ) throws {
        guard index >= 0,
              depth >= 0,
              depth <= AccessibilityLimits.maximumDepth,
              parentIndex.map({ $0 >= 0 && $0 < index }) ?? true
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Accessibility node hierarchy is invalid."
            )
        }
        guard !(secure && value != nil) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Secure accessibility nodes must not expose a value."
            )
        }
        guard checked == nil || checkable == true else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Only a checkable accessibility node can be checked."
            )
        }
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
        self.applicationID = applicationID?.isEmpty == true ? nil : applicationID
        self.nativeRole = nativeRole?.isEmpty == true ? nil : nativeRole
    }

    /// The same node owned by `applicationID`. Providers that learn the owner after the walk
    /// (iOS resolves a process to its bundle once per process) attach it here.
    public func withApplicationID(_ applicationID: String?) -> AccessibilityNode {
        var copy = self
        copy.applicationID = applicationID?.isEmpty == true ? nil : applicationID
        return copy
    }
}

public struct AccessibilityTreePayload: Hashable, Sendable {
    public let geometry: ScreenGeometry
    public let nodes: [AccessibilityNode]
    /// Frontmost application the capture belongs to (bundle identifier or package), when known.
    public let applicationID: String?
    /// `node_limit`, `depth_limit` or `probe_limit` when a bound cut the tree; `nil` when complete.
    public let truncationReason: String?
    /// Where the system keyboard is drawn, when the platform identified it apart from this tree
    /// (iOS: the keyboard container of the automation view, read only with keys on screen); `nil`
    /// when no keyboard is up or the source did not tell. The keyboard's unnamed parts in this
    /// tree are the ones inside it.
    public let keyboardFrame: ScreenRect?

    public init(
        geometry: ScreenGeometry,
        nodes: [AccessibilityNode],
        applicationID: String? = nil,
        truncationReason: String? = nil,
        keyboardFrame: ScreenRect? = nil
    ) throws {
        guard !nodes.isEmpty, nodes.count <= AccessibilityLimits.maximumNodeCount else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Accessibility tree must contain a bounded non-empty node list."
            )
        }
        self.geometry = geometry
        self.nodes = nodes
        self.applicationID = applicationID?.isEmpty == true ? nil : applicationID
        self.truncationReason = truncationReason
        self.keyboardFrame = keyboardFrame
    }
}

/// One canonical accessibility tree read through one finite device Session.
public struct AccessibilityTreeResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let document: AccessibilityTreeDocument

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        document: AccessibilityTreeDocument
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.document = document
    }
}

public struct AccessibilityHitTestPayload: Hashable, Sendable {
    public let geometry: ScreenGeometry
    public let node: AccessibilityNode?

    public init(geometry: ScreenGeometry, node: AccessibilityNode?) {
        self.geometry = geometry
        self.node = node
    }
}

public struct AccessibilityHitTestResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let point: NormalizedPoint
    public let geometry: ScreenGeometry
    public let node: AccessibilityNode?

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        point: NormalizedPoint,
        geometry: ScreenGeometry,
        node: AccessibilityNode?
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.point = point
        self.geometry = geometry
        self.node = node
    }
}
