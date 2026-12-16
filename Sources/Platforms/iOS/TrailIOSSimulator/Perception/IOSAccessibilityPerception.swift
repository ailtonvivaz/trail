import Foundation
import TrailIOSAccessibility
import TrailRuntime

/// One node of the host accessibility tree, in preorder, as Perception needs it.
public struct IOSAccessibilityTreeNode: Sendable, Hashable {
    public let index: Int
    public let parentIndex: Int?
    public let candidate: IOSAccessibilityCandidate
    public let selected: Bool?
    public let traitsRaw: UInt64?
    public let heading: Bool?
    public let checkable: Bool?
    public let checked: Bool?
    /// The guest process the element belongs to; `nil` when the translation did not say.
    public let processID: Int32?
    /// The application that process runs; `nil` when it runs none (a WebKit WebContent service
    /// the app owns) or the host could not tell. Filled by `IOSAccessibilityTree.attributed`.
    public let applicationID: String?

    public init(
        index: Int,
        parentIndex: Int?,
        candidate: IOSAccessibilityCandidate,
        selected: Bool? = nil,
        traitsRaw: UInt64? = nil,
        heading: Bool? = nil,
        checkable: Bool? = nil,
        checked: Bool? = nil,
        processID: Int32? = nil,
        applicationID: String? = nil
    ) {
        self.index = index
        self.parentIndex = parentIndex
        self.candidate = candidate
        self.selected = selected
        self.traitsRaw = traitsRaw
        self.heading = heading
        self.checkable = checkable
        self.checked = checked
        self.processID = processID
        self.applicationID = applicationID
    }

    func attributed(to applicationID: String?) -> Self {
        Self(
            index: index,
            parentIndex: parentIndex,
            candidate: candidate,
            selected: selected,
            traitsRaw: traitsRaw,
            heading: heading,
            checkable: checkable,
            checked: checked,
            processID: processID,
            applicationID: applicationID
        )
    }
}

/// One read of the host accessibility tree of the frontmost application.
public struct IOSAccessibilityTree: Sendable, Hashable {
    public let geometry: ScreenGeometry
    public let nodes: [IOSAccessibilityTreeNode]
    public let rootProcessID: Int32?
    /// Why the reader stopped early (`node_limit`, `depth_limit`, `probe_limit`); `nil` if it did not.
    public let truncationReason: String?
    /// The bundle identifier of the frontmost application, when the host could tell.
    public let rootBundleIdentifier: String?
    /// Whether that application is a system view service, which draws inside another app.
    public let rootIsViewService: Bool

    public init(
        geometry: ScreenGeometry,
        nodes: [IOSAccessibilityTreeNode],
        rootProcessID: Int32?,
        truncationReason: String?,
        rootBundleIdentifier: String? = nil,
        rootIsViewService: Bool = false
    ) {
        self.geometry = geometry
        self.nodes = nodes
        self.rootProcessID = rootProcessID
        self.truncationReason = truncationReason
        self.rootBundleIdentifier = rootBundleIdentifier
        self.rootIsViewService = rootIsViewService
    }

    /// Names the application each node's process runs, and the root's, with one resolution
    /// per process. The same attribution `trail accessibility tree` gives each node its owner
    /// with (`IOSSimulatorProcessIdentity.applicationIDs`), so both read the same app.
    package func attributed(
        resolving resolve: (Int32) -> String? = IOSSimulatorProcessIdentity.bundleIdentifier(processID:),
        isViewService: (Int32) -> Bool = IOSSimulatorProcessIdentity.isViewService(processID:)
    ) -> Self {
        let owners = IOSSimulatorProcessIdentity.applicationIDs(
            of: [rootProcessID] + nodes.map(\.processID),
            resolving: resolve
        )
        return Self(
            geometry: geometry,
            nodes: zip(nodes, owners.dropFirst()).map { node, owner in node.attributed(to: owner) },
            rootProcessID: rootProcessID,
            truncationReason: truncationReason,
            rootBundleIdentifier: owners[0],
            rootIsViewService: rootProcessID.map(isViewService) ?? false
        )
    }
}

/// Turns one host accessibility read into the platform observation the Runtime builds a
/// `PerceptionSnapshot` from. Pure: every rule here was measured.
public enum IOSAccessibilityPerceptionMapper {
    public static func observation(
        _ tree: IOSAccessibilityTree,
        applicationID: String
    ) throws -> PlatformPerceptionObservation {
        guard let root = tree.nodes.first, root.parentIndex == nil else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS accessibility tree has no root application.",
                retryable: true
            )
        }
        // Nodes of another application sit in the app's area but are not the app: the status
        // bar (SpringBoard), found by the hit-test recovery. Its clock would change the
        // fingerprint every minute. A node goes with its subtree, so preorder stays intact.
        // Another *process* is not another application: a WKWebView's content lives in WebKit's
        // WebContent service, which runs no app (a production app's payment screen: dropping it by process id
        // hid every web element the accessibility tree showed). The owner rule is the tree's
        // (`AccessibilityTreeBuilder`): a node with no application of its own is the app's.
        let rootApplicationID = tree.rootBundleIdentifier ?? root.applicationID
        var dropped: Set<Int> = []
        var newIndex: [Int: Int] = [:]
        var kept: [IOSAccessibilityTreeNode] = []
        for node in tree.nodes {
            if let parent = node.parentIndex, dropped.contains(parent) {
                dropped.insert(node.index)
                continue
            }
            if (node.applicationID ?? rootApplicationID) != rootApplicationID {
                dropped.insert(node.index)
                continue
            }
            newIndex[node.index] = kept.count
            kept.append(node)
        }

        var textClipped = false
        var keyboardVisible = false
        let keyboard = keyboardContainer(
            in: kept,
            parent: { node in node.parentIndex.flatMap { newIndex[$0] } },
            viewport: tree.geometry.viewportInScreenPoints
        )
        let keyboardPlaceholders = keyboard.map { keyboardPlaceholders(in: kept, keyboard: $0) } ?? []
        var nodes = try kept.enumerated().map { offset, node in
            let candidate = node.candidate
            let role: PerceptionRole
            if candidate.secure {
                role = .secureTextField
            } else if offset == keyboard || keyboardPlaceholders.contains(offset) {
                role = .keyboard
            } else {
                role = IOSAccessibilityRoles.canonical(
                    role: candidate.role, subrole: candidate.subrole, traitsRaw: node.traitsRaw)
            }
            if role == .key || role == .keyboard { keyboardVisible = true }
            let isText = IOSAccessibilityFill.isTextEntry(candidate)
            return PlatformPerceptionNode(
                index: offset,
                parentIndex: try node.parentIndex.map { parent in
                    guard let mapped = newIndex[parent] else {
                        throw TrailError(
                            code: .protocolMismatch,
                            message: "The iOS accessibility tree is not in preorder."
                        )
                    }
                    return mapped
                },
                role: role,
                platformRole: nonEmpty(candidate.role) ?? "AXUnknown",
                accessibilityIdentifier: clip(candidate.identifier, &textClipped),
                label: clip(candidate.label, &textClipped),
                title: nil,
                value: role == .secureTextField ? nil : clip(candidate.value, &textClipped),
                placeholder: clip(candidate.placeholder, &textClipped),
                frameInScreenPoints: candidate.frameInScreenPoints ?? zeroRect,
                // UIKit answers AXEnabled for every real element; an absent one is synthetic.
                enabled: candidate.enabled ?? true,
                // `AXFocused` proves keyboard focus on a text field; on any other role it is
                // not known to mean anything, so it is not reported.
                focused: isText ? (candidate.focused ?? false) : nil,
                selected: node.selected,
                heading: node.heading,
                checkable: node.checkable,
                checked: node.checked,
                // The host tree names a scroll container (`AXScrollArea`) but never whether
                // it can move further; `canScroll*` stay unobserved and the scroll reads the end
                // from an unchanged container instead.
                scrollable: candidate.role == "AXScrollArea" ? true : nil,
                activationPointInScreenPoints: candidate.activationPointInScreenPoints
            )
        }

        try requireRequestedApplication(in: tree, applicationID: applicationID)
        if let owner = try systemSurfaceOwner(in: tree, nodes: nodes, applicationID: applicationID) {
            // The surface over the app is a system window, as Android reports its dialogs: its
            // elements are ordinary elements the agent reads and targets.
            nodes[0] = systemWindow(nodes[0], owner: owner, viewport: tree.geometry.viewportInScreenPoints)
        }

        let truncationReason: String? = switch (tree.truncationReason, textClipped) {
        case let (reason?, true): "\(reason),text_limit"
        case let (reason?, false): reason
        case (nil, true): "text_limit"
        case (nil, false): nil
        }
        return PlatformPerceptionObservation(
            applicationID: applicationID,
            geometry: tree.geometry,
            nodes: nodes,
            truncated: truncationReason != nil,
            truncationReason: truncationReason,
            keyboardVisible: keyboardVisible
        )
    }

    /// Where the software keyboard is drawn in an automation read (the named keyboard, else
    /// `keyboardContainer`), or `nil`
    /// with no system keyboard up. The screen reader's tree hangs the keyboard's unnamed parts
    /// loose beside its keys; this frame is what tells them from the app's content there.
    public static func keyboardFrame(in tree: IOSAccessibilityTree) -> ScreenRect? {
        // A read that names the keyboard (`AXKeyboard`) gives its frame directly.
        if let named = tree.nodes.first(where: { node in
            IOSAccessibilityRoles.canonical(
                role: node.candidate.role,
                subrole: node.candidate.subrole,
                traitsRaw: node.traitsRaw
            ) == .keyboard
        }) {
            return named.candidate.frameInScreenPoints
        }
        let position = Dictionary(
            tree.nodes.enumerated().map { ($0.element.index, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        guard let keyboard = keyboardContainer(
            in: tree.nodes,
            parent: { node in node.parentIndex.flatMap { position[$0] } },
            viewport: tree.geometry.viewportInScreenPoints
        ) else { return nil }
        return tree.nodes[keyboard].candidate.frameInScreenPoints
    }

    /// The element that is the software keyboard, as a position in `nodes`, when the tree names
    /// none (`AXKeyboard`). The automation read vends the keyboard as plain groups around its
    /// keys (the suggestion bar, the layout, the dictation row), iOS 27.2: the
    /// container is the keys' nearest common ancestor, widened up while the ancestor is not the
    /// whole screen, so the bar above the keys joins it, and it must reach the screen's bottom.
    /// Keys only, by trait and geometry: never
    /// by an identifier or a label's wording.
    static func keyboardContainer(
        in nodes: [IOSAccessibilityTreeNode],
        parent: (IOSAccessibilityTreeNode) -> Int?,
        viewport: ScreenRect
    ) -> Int? {
        // The system keyboard is up for a focused text field; keys with none focused are the app's
        // own keypad (a PIN pad at the bottom carries the keyboardKey trait too).
        guard nodes.contains(where: { IOSAccessibilityFill.isTextEntry($0.candidate) && $0.candidate.focused == true })
        else { return nil }
        var keyPaths: [[Int]] = []
        for (offset, node) in nodes.enumerated() {
            let role = IOSAccessibilityRoles.canonical(
                role: node.candidate.role,
                subrole: node.candidate.subrole,
                traitsRaw: node.traitsRaw
            )
            if role == .keyboard { return nil }
            guard role == .key else { continue }
            var path: [Int] = []
            var cursor = parent(node)
            while let current = cursor {
                path.append(current)
                cursor = parent(nodes[current])
            }
            keyPaths.append(path.reversed())
        }
        guard var common = keyPaths.first else { return nil }
        for path in keyPaths.dropFirst() {
            common = Array(zip(common, path).prefix { $0 == $1 }.map(\.0))
        }
        // `common` runs root first; the deepest entry is the nearest common ancestor.
        let wholeScreen = viewport.height * 0.75
        var container: Int?
        for position in common.reversed() {
            guard nodes[position].parentIndex != nil,
                  let frame = nodes[position].candidate.frameInScreenPoints,
                  frame.height < wholeScreen
            else { break }
            container = position
        }
        // The system keyboard rises from the screen's bottom; an app's own keypad (a PIN pad)
        // drawn above it is not the keyboard.
        guard let container,
              let frame = nodes[container].candidate.frameInScreenPoints,
              abs((frame.y + frame.height) - (viewport.y + viewport.height)) <= 2
        else { return nil }
        return container
    }

    /// Empty groups the app's own hierarchy holds where the keyboard is drawn: UIKit leaves a
    /// childless, unlabelled `inputView` with the keyboard's exact frame in another branch
    /// (measured, iOS 27.2). They are the keyboard's place, not content.
    static func keyboardPlaceholders(in nodes: [IOSAccessibilityTreeNode], keyboard: Int) -> Set<Int> {
        guard let frame = nodes[keyboard].candidate.frameInScreenPoints else { return [] }
        let parents = Set(nodes.compactMap(\.parentIndex))
        var placeholders: Set<Int> = []
        for (offset, node) in nodes.enumerated() where offset != keyboard {
            guard !parents.contains(node.index),
                  (node.candidate.label ?? "").isEmpty,
                  node.candidate.role == "AXGroup",
                  let other = node.candidate.frameInScreenPoints,
                  abs(other.x - frame.x) <= 1, abs(other.y - frame.y) <= 1,
                  abs(other.width - frame.width) <= 1, abs(other.height - frame.height) <= 1
            else { continue }
            placeholders.insert(offset)
        }
        return placeholders
    }

    /// Refuses the tree of another application. For a few seconds after one app replaces another
    /// in front, the frontmost accessibility application is still the one that left (measured, iOS
    /// 27.2): its elements would be read, and tapped, as the requested app's. SpringBoard has its
    /// own rule (`systemSurfaceOwner`), and a view service at the root is taken as the app it draws in.
    static func requireRequestedApplication(in tree: IOSAccessibilityTree, applicationID: String) throws {
        guard let owner = tree.rootBundleIdentifier,
              owner != applicationID,
              owner != IOSSimulatorProcessIdentity.springBoardBundleIdentifier,
              !tree.rootIsViewService
        else { return }
        throw TrailError(
            code: .applicationNotForeground,
            message: "The screen still answers for another application, not the requested one.",
            retryable: true,
            details: [
                .init(key: "expected", value: applicationID),
                .init(key: "observed", value: owner),
            ]
        )
    }

    /// With a system alert up, the frontmost accessibility application is SpringBoard and its
    /// tree is the alert (measured, notification request, iOS 26.2). The app underneath
    /// cannot be read until the agent acts on it. SpringBoard in front with no button is not drawn
    /// over the app (Home, App Library): the app is simply not in front. Nor is the Home screen:
    /// its icons are buttons too, but each one's identifier is its own name (identifier equals
    /// label). An alert's buttons carry no identifier (notification request, iOS 26.2) or one that
    /// is not their label (camera permission, iOS 27.2: `kTCCServiceCamera-allow-button` on
    /// "Permitir"); an alert also says something (a text). Structure only,
    /// never a label's wording. Returns the surface's owner, or `nil` when the tree is the
    /// requested application's.
    static func systemSurfaceOwner(
        in tree: IOSAccessibilityTree,
        nodes: [PlatformPerceptionNode],
        applicationID: String
    ) throws -> String? {
        let owner = IOSSimulatorProcessIdentity.springBoardBundleIdentifier
        guard tree.rootBundleIdentifier == owner, applicationID != owner else { return nil }
        let hasAlertButton = nodes.contains {
            guard $0.role == .button, $0.enabled, let label = $0.label else { return false }
            guard let identifier = $0.accessibilityIdentifier else { return true }
            return identifier != label
        }
        let saysSomething = nodes.contains { $0.role == .text && $0.label != nil }
        guard hasAlertButton, saysSomething else {
            throw TrailError(
                code: .applicationNotForeground,
                message: "SpringBoard is in front of the requested application.",
                // Right after a launch the read may still be SpringBoard's for a few seconds.
                retryable: true,
                details: [
                    .init(key: "expected", value: applicationID),
                    .init(key: "observed", value: owner),
                ]
            )
        }
        return owner
    }

    /// The root of a system surface's tree, as the `window` that carries its owner. An
    /// application root reports no frame of its own; the window spans the screen.
    private static func systemWindow(
        _ root: PlatformPerceptionNode,
        owner: String,
        viewport: ScreenRect
    ) -> PlatformPerceptionNode {
        let hasFrame = root.frameInScreenPoints.width > 0 && root.frameInScreenPoints.height > 0
        return PlatformPerceptionNode(
            index: root.index,
            parentIndex: root.parentIndex,
            role: .window,
            platformRole: root.platformRole,
            accessibilityIdentifier: root.accessibilityIdentifier,
            label: root.label,
            title: root.title,
            value: root.value,
            placeholder: root.placeholder,
            frameInScreenPoints: hasFrame ? root.frameInScreenPoints : viewport,
            enabled: root.enabled,
            focused: root.focused,
            selected: root.selected,
            heading: root.heading,
            checkable: root.checkable,
            checked: root.checked,
            systemOwner: owner,
            scrollable: root.scrollable,
            canScrollForward: root.canScrollForward,
            canScrollBackward: root.canScrollBackward,
            activationPointInScreenPoints: root.activationPointInScreenPoints
        )
    }

    private static let zeroRect: ScreenRect = {
        do {
            return try ScreenRect(x: 0, y: 0, width: 0, height: 0)
        } catch {
            preconditionFailure("A zero rectangle is always valid: \(error)")
        }
    }()

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }

    /// Bounds a field to Perception's per-field limit on a UTF-8 boundary.
    private static func clip(_ text: String?, _ clipped: inout Bool) -> String? {
        guard let text = nonEmpty(text) else { return nil }
        let limit = PerceptionLimits.maximumTextBytes
        guard text.utf8.count > limit else { return text }
        clipped = true
        var result = ""
        var used = 0
        for character in text {
            let size = String(character).utf8.count
            guard used + size <= limit else { break }
            result.append(character)
            used += size
        }
        return result
    }
}
