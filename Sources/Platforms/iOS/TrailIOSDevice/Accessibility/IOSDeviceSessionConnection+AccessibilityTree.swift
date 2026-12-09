import CoreGraphics
import Foundation
import TrailIOSAccessibility
import TrailLogging
import TrailRuntime

/// One element of a physical iPhone's tree in the vocabulary of the Tools' accessibility tree (the roles the
/// canonical tree builder reads: the AX role strings the simulator reports). Frames stay in the UI's own space,
/// in points, like Perception's (decision 10 of the plan).
public struct IOSDeviceAccessibilityTreeNode: Sendable, Hashable {
    public let index: Int
    public let parentIndex: Int?
    public let depth: Int
    /// An `AX…` role (`AXButton`, `AXStaticText`, …), from the element's `XCUIElementType`.
    public let role: String
    public let subrole: String?
    public let label: String?
    public let identifier: String?
    /// Never set on a secure field.
    public let value: String?
    public let placeholder: String?
    public let frameInScreenPoints: ScreenRect?
    public let enabled: Bool
    public let focused: Bool?
    public let selected: Bool
    public let traitsRaw: UInt64
    public let secure: Bool
    public let heading: Bool
    public let checkable: Bool
    /// Only on a checkable node whose value is `1` or `0`.
    public let checked: Bool?
    /// The phone's own type, kept for `nativeRole` (`automation:<XCUIElementType raw value>`).
    public let nativeRole: String

    public init(
        index: Int, parentIndex: Int? = nil, depth: Int = 0, role: String, subrole: String? = nil,
        label: String? = nil, identifier: String? = nil, value: String? = nil, placeholder: String? = nil,
        frameInScreenPoints: ScreenRect? = nil, enabled: Bool = true, focused: Bool? = nil, selected: Bool = false,
        traitsRaw: UInt64 = 0, secure: Bool = false, heading: Bool = false, checkable: Bool = false,
        checked: Bool? = nil, nativeRole: String = "automation:0"
    ) {
        self.index = index
        self.parentIndex = parentIndex
        self.depth = depth
        self.role = role
        self.subrole = subrole
        self.label = label
        self.identifier = identifier
        self.value = value
        self.placeholder = placeholder
        self.frameInScreenPoints = frameInScreenPoints
        self.enabled = enabled
        self.focused = focused
        self.selected = selected
        self.traitsRaw = traitsRaw
        self.secure = secure
        self.heading = heading
        self.checkable = checkable
        self.checked = checked
        self.nativeRole = nativeRole
    }
}

/// A read of the app's tree: the nodes (pre-order, `parentIndex` into the list), where the keyboard is drawn, and
/// the geometry the session reports.
public struct IOSDeviceAccessibilityTreeReading: Sendable, Hashable {
    public let applicationID: String
    public let geometry: ScreenGeometry
    public let nodes: [IOSDeviceAccessibilityTreeNode]
    /// `node_limit`, `depth_limit` or `time_budget` when a bound cut the walk; `nil` when complete.
    public let truncationReason: String?
    /// The keyboard container's frame, or the union of the keys' when the phone shows no container; `nil` without keys.
    public let keyboardFrame: ScreenRect?

    public init(
        applicationID: String, geometry: ScreenGeometry, nodes: [IOSDeviceAccessibilityTreeNode],
        truncationReason: String? = nil, keyboardFrame: ScreenRect? = nil
    ) {
        self.applicationID = applicationID
        self.geometry = geometry
        self.nodes = nodes
        self.truncationReason = truncationReason
        self.keyboardFrame = keyboardFrame
    }
}

/// What is at a point of the panel: the element (any process may draw there) and the geometry.
public struct IOSDeviceAccessibilityHitReading: Sendable, Hashable {
    public let geometry: ScreenGeometry
    public let node: IOSDeviceAccessibilityTreeNode?
    /// The application the element belongs to when it is the app's own process; `nil` for another process.
    public let applicationID: String?

    public init(geometry: ScreenGeometry, node: IOSDeviceAccessibilityTreeNode?, applicationID: String?) {
        self.geometry = geometry
        self.node = node
        self.applicationID = applicationID
    }
}

/// The accessibility tree and hit test of a physical iPhone as the Tools provider borrows them from the Session's
/// connection (narrow, never kept).
public protocol IOSDeviceAccessibilityTreeConnection: DeviceSessionConnection {
    /// The tree of the one named, else the one in front of the device, else the Session's selected one.
    /// Refuses `device_locked`, `application_not_running` and `application_not_foreground`.
    func readAccessibilityTree(applicationID: String?) async throws -> IOSDeviceAccessibilityTreeReading
    /// The element at `point`, normalized in the panel as the mirror and the screenshot show it.
    func accessibilityHitTest(at point: NormalizedPoint) async throws -> IOSDeviceAccessibilityHitReading
}

extension IOSDeviceSessionConnection: IOSDeviceAccessibilityTreeConnection {
    private static let treeLogger = TrailLogger(.ios, "device-ax-tree")

    public func readAccessibilityTree(applicationID: String?) async throws -> IOSDeviceAccessibilityTreeReading {
        let candidates = try await resolveAccessibilityApplications(applicationID)
        var application = candidates[0]
        let walk: IOSDeviceAXWalk
        do {
            walk = try await readApplicationTree(applicationID: application)
        } catch let error as TrailError where candidates.count > 1 && error.code != .deviceNotReady {
            // The Home screen's tree is SpringBoard's; if the phone does not vend it, the selected app answers.
            // A device that is not ready (locked) says so as it is: the selected app would hide it.
            Self.treeLogger.debug(
                "accessibility tree of the home application failed; reading the selected application",
                ["error": .error(error)])
            application = candidates[1]
            walk = try await readApplicationTree(applicationID: application)
        }
        let geometry = try await treeGeometry(rootFrame: walk.nodes.first?.frame)
        let nodes = try IOSDeviceAccessibilityTreeMapper.nodes(of: walk)
        return IOSDeviceAccessibilityTreeReading(
            applicationID: application,
            geometry: geometry,
            nodes: nodes,
            truncationReason: walk.truncation?.rawValue,
            keyboardFrame: try IOSDeviceAccessibilityTreeMapper.keyboardFrame(of: walk))
    }

    /// The screen geometry reconciled with a tree's root frame (`reconciledTreeGeometry`), remembering the interface's
    /// grid it found so a VoiceOver receipt can normalize the cursor's frame without reading the tree.
    func treeGeometry(rootFrame: CGRect?) async throws -> ScreenGeometry {
        let lockdown = try await screenGeometry()
        let geometry = Self.reconciledTreeGeometry(lockdown, rootFrame: rootFrame)
        guard rootFrame != nil else { return geometry }
        uiGrid.withLock {
            $0 = IOSDeviceUIGrid(
                lockdownViewport: lockdown.viewportInScreenPoints,
                held: lockdown.devicePhysicalOrientation,
                viewport: geometry.viewportInScreenPoints)
        }
        return geometry
    }

    /// Reconciles `geometry` with the app root's AX frame when iPad Display Zoom ("More Space") renders the UI
    /// at a larger logical point grid than lockdown's physical panel (e.g. 1389×970 vs 1194×834 at 2×), so
    /// Inspector overlays and normalized element coordinates align with the screen.
    static func reconciledTreeGeometry(_ geometry: ScreenGeometry, rootFrame: CGRect?) -> ScreenGeometry {
        guard let rootFrame, rootFrame.width.isFinite, rootFrame.height.isFinite,
              rootFrame.width >= 100, rootFrame.height >= 100
        else { return geometry }
        let current = geometry.viewportInScreenPoints
        if abs(current.width - Double(rootFrame.width)) <= 2,
           abs(current.height - Double(rootFrame.height)) <= 2
        {
            return geometry
        }
        let scale = geometry.scale
        let pixelWidth = Int((Double(rootFrame.width) * scale).rounded())
        let pixelHeight = Int((Double(rootFrame.height) * scale).rounded())
        guard pixelWidth > 0, pixelHeight > 0,
              let rect = try? ScreenRect(x: 0, y: 0, width: Double(rootFrame.width), height: Double(rootFrame.height)),
              let pixels = try? ScreenPixelSize(width: pixelWidth, height: pixelHeight)
        else { return geometry }
        let display: ScreenDisplay? = geometry.display.flatMap { existing in
            let native = pixelWidth > pixelHeight
                ? (try? ScreenPixelSize(width: pixelHeight, height: pixelWidth)) ?? existing.nativePixelSize
                : pixels
            return try? ScreenDisplay(
                identifier: existing.identifier,
                panelCount: existing.panelCount,
                posture: existing.posture,
                nativePixelSize: native,
                contentRotation: existing.contentRotation
            )
        }
        return (try? ScreenGeometry(
            viewportInScreenPoints: rect,
            pixelSize: pixels,
            scale: scale,
            devicePhysicalOrientation: geometry.devicePhysicalOrientation,
            display: display,
            cornerRadii: geometry.cornerRadii
        )) ?? geometry
    }

    public func accessibilityHitTest(at point: NormalizedPoint) async throws -> IOSDeviceAccessibilityHitReading {
        let application = try await resolveAccessibilityApplications(nil)[0]
        let (remoteAX, lookup) = try await requireReadableAccessibility()
        let pid = try await resolvePID(of: application, lookup: lookup)
        // The point is in the screen geometry's space, which is the UI's (turned when it draws sideways): the
        // phone's hit test speaks the UI's points.
        guard let space = try await elementSpace(applicationID: application) else {
            throw TrailError(
                code: .applicationNotForeground,
                message: "The application's orientation could not be read; retry with the application in front.",
                retryable: true,
                details: [.init(key: "applicationId", value: application)])
        }
        let uiPoint = space.points(of: point)
        let queryPoint = hitTestPoint(forUIPoint: uiPoint, in: space)
        let hit = try await remoteAX.withReader { try await $0.hitTest(at: queryPoint) }
        let geometry = try await screenGeometry()
        guard let hit else {
            return IOSDeviceAccessibilityHitReading(geometry: geometry, node: nil, applicationID: nil)
        }
        let node = try IOSDeviceAccessibilityTreeMapper.node(hit, index: 0)
        return IOSDeviceAccessibilityHitReading(
            geometry: geometry, node: node, applicationID: hit.object.pid == Int64(pid) ? application : nil)
    }

    /// The applications a tree read is about, in order: the one named; else the one in front of the device (the
    /// application context's focused application); else, on the Home screen, SpringBoard (the home application)
    /// followed by the Session's selected one in case the phone does not vend SpringBoard's tree (unconfirmed on a
    /// device, study.md §1); else the selected one. The tree is the current screen's, so the selected application
    /// only answers when nothing else does.
    func resolveAccessibilityApplications(_ applicationID: String?) async throws -> [String] {
        if let applicationID { return [applicationID] }
        var fallbackReason: StaticString = "no application context"
        var home: String?
        if let applicationContext {
            do {
                let observation = try await applicationContext.reconcile()
                if let foreground = observation.visibleApplicationIDs.first { return [foreground] }
                home = observation.homeApplicationID
                fallbackReason = "nothing in front of the device"
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                fallbackReason = "foreground read failed"
                Self.treeLogger.debug(
                    "accessibility tree could not read the application in front",
                    ["error": .error(error)])
            }
        }
        let selected = await sessionBinding.selectedApplicationID()
        if let home { return [home] + (selected.map { [$0] } ?? []) }
        if let selected {
            Self.treeLogger.debug(
                "accessibility tree falls back to the Session's selected application",
                ["reason": .public(fallbackReason)])
            return [selected]
        }
        throw TrailError(
            code: .applicationNotRunning,
            message: "No application is in front of the device and none is selected. Launch one first.",
            retryable: true)
    }
}

/// The pure mapping of the phone's nodes to the tree vocabulary.
public enum IOSDeviceAccessibilityTreeMapper {
    /// `UIAccessibilityTraitToggleButton` (iOS 17+).
    static let toggleButtonTraitBit: UInt64 = 1 << 53

    static func nodes(of walk: IOSDeviceAXWalk) throws -> [IOSDeviceAccessibilityTreeNode] {
        try walk.nodes.enumerated().map { try node($1, index: $0) }
    }

    static func node(_ node: IOSDeviceAXNode, index: Int) throws -> IOSDeviceAccessibilityTreeNode {
        let type = IOSAutomationElementType(rawValue: node.automationType)
        let (role, typeSubrole) = axRole(of: type)
        let secure = type == .secureTextField || node.traits & IOSDeviceAccessibilityPerceptionMapper.secureTraitBit != 0
        let checkable = [.checkBox, .switch, .toggle].contains(type) || node.traits & toggleButtonTraitBit != 0
        let text = node.value.isEmpty ? node.valueDescription : node.value
        let isTextEntry = [.textField, .secureTextField, .textView, .searchField].contains(type)
        return IOSDeviceAccessibilityTreeNode(
            index: index, parentIndex: node.parentIndex, depth: node.depth, role: role,
            subrole: secure ? "AXSecureTextField" : typeSubrole,
            label: nonEmpty(node.label), identifier: nonEmpty(node.identifier),
            value: secure ? nil : nonEmpty(text), placeholder: nonEmpty(node.placeholder),
            frameInScreenPoints: try rect(node.frame), enabled: node.isEnabled,
            focused: isTextEntry ? node.isFocused : nil, selected: node.isSelected,
            traitsRaw: node.traits, secure: secure,
            heading: node.traits & IOSDeviceAccessibilityPerceptionMapper.headerTraitBit != 0,
            checkable: checkable, checked: checkable ? checkState(node.value) : nil,
            nativeRole: "automation:\(node.automationType)")
    }

    /// Where the keyboard is drawn: the keyboard element's frame, else the union of the keys' frames; `nil` without
    /// keys. (The simulator asks the automation view a second time for the container; this read already is it.)
    static func keyboardFrame(of walk: IOSDeviceAXWalk) throws -> ScreenRect? {
        func isKeyboard(_ node: IOSDeviceAXNode) -> Bool {
            IOSAutomationElementType(rawValue: node.automationType) == .keyboard
        }
        func isKey(_ node: IOSDeviceAXNode) -> Bool {
            IOSAutomationElementType(rawValue: node.automationType) == .key
                || node.traits & IOSAccessibilityRoles.keyboardKeyTraitBit != 0
        }
        let containers = walk.nodes.filter(isKeyboard).compactMap(\.frame).filter { !$0.isEmpty }
        if let container = containers.first { return try rect(container) }
        let keys = walk.nodes.filter(isKey).compactMap(\.frame).filter { !$0.isEmpty }
        guard let first = keys.first else { return nil }
        return try rect(keys.dropFirst().reduce(first) { $0.union($1) })
    }

    /// The `AX…` role the canonical tree builder reads for an `XCUIElementType`. A type with no counterpart is the
    /// generic group; the builder then reads the traits, like it does for a UIKit element without a role.
    private static func axRole(of type: IOSAutomationElementType?) -> (role: String, subrole: String?) {
        switch type {
        case .application: ("AXApplication", nil)
        case .window: ("AXWindow", nil)
        case .button: ("AXButton", nil)
        case .popUpButton: ("AXPopUpButton", nil)
        case .menuButton: ("AXMenuButton", nil)
        case .comboBox: ("AXComboBox", nil)
        case .picker, .datePicker: ("AXPicker", nil)
        case .pickerWheel: ("AXPickerWheel", nil)
        case .`switch`, .toggle: ("AXSwitch", nil)
        case .checkBox: ("AXCheckBox", nil)
        case .radioButton: ("AXRadioButton", nil)
        case .tab: ("AXRadioButton", "AXTabButton")
        case .link: ("AXLink", nil)
        case .image, .icon: ("AXImage", nil)
        case .searchField: ("AXSearchField", nil)
        case .scrollView: ("AXScrollArea", nil)
        case .staticText: ("AXStaticText", nil)
        case .textField, .secureTextField: ("AXTextField", nil)
        case .textView: ("AXTextArea", nil)
        case .slider: ("AXSlider", nil)
        case .stepper: ("AXIncrementor", nil)
        case .progressIndicator, .activityIndicator: ("AXProgressIndicator", nil)
        case .table: ("AXTable", nil)
        case .outline: ("AXOutline", nil)
        case .collectionView: ("AXCollection", nil)
        case .grid: ("AXGrid", nil)
        case .tableRow, .outlineRow: ("AXRow", nil)
        case .cell: ("AXCell", nil)
        case .tabBar: ("AXTabBar", nil)
        case .tabGroup: ("AXTabGroup", nil)
        case .webView: ("AXWebArea", nil)
        case .keyboard: ("AXKeyboard", nil)
        case .key: ("AXKey", nil)
        default: ("AXGroup", nil)
        }
    }

    private static func checkState(_ value: String) -> Bool? {
        switch value {
        case "1": true
        case "0": false
        default: nil
        }
    }

    private static func nonEmpty(_ text: String) -> String? { text.isEmpty ? nil : text }

    private static func rect(_ frame: CGRect?) throws -> ScreenRect? {
        guard let frame, frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite else {
            return nil
        }
        return try ScreenRect(x: frame.minX, y: frame.minY, width: max(frame.width, 0), height: max(frame.height, 0))
    }

    private static func rect(_ frame: CGRect) throws -> ScreenRect? { try rect(Optional(frame)) }
}
