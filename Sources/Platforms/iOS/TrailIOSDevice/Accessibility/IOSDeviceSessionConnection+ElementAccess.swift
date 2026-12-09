import CoreGraphics
import Foundation
import TrailIOSAccessibility
import TrailLogging
import TrailRuntime

/// Where the points of one element action live. The accessibility tree draws the UI the way the app does
/// (a landscape app reports a 874×402 root), the HID digitizer is always the portrait panel, and the session's
/// `ScreenGeometry` keeps the panel's portrait viewport: so the viewport the element's frame is read against is the
/// app's own, found here, and `IOSDeviceAXCoordinates` carries a point from that space to the panel.
struct IOSDeviceElementSpace: Sendable {
    /// The UI's own viewport, in points (landscape when the app draws landscape).
    let uiViewport: ScreenRect
    let held: DevicePhysicalOrientation
    let scale: Double

    var uiIsLandscape: Bool { uiViewport.width > uiViewport.height }

    /// The geometry element targeting normalizes against.
    func geometry() throws -> ScreenGeometry {
        try ScreenGeometry(viewportInScreenPoints: uiViewport, scale: scale)
    }

    /// A point normalized in the UI's space, in points of the UI (what the hit test asks).
    func points(of point: NormalizedPoint) -> CGPoint {
        CGPoint(x: uiViewport.x + point.x * uiViewport.width, y: uiViewport.y + point.y * uiViewport.height)
    }

    /// The panel point (HID) of a point normalized in the UI's space.
    func panelPoint(fromUI point: NormalizedPoint) throws -> NormalizedPoint {
        let panel = IOSDeviceAXCoordinates.panelPoint(fromUI: point.x, point.y, held: held, uiIsLandscape: uiIsLandscape)
        return try NormalizedPoint(x: panel.x, y: panel.y)
    }
}

extension IOSDeviceSessionConnection {
    /// The space of an action on `applicationID`'s screen. Reads the app's own root frame when available so
    /// both sideways UIs and scaled Display Zoom modes ("More Space" on iPad, e.g. 1389×970 vs lockdown
    /// 1194×834) normalize element coordinates against the exact coordinate space the AX tree reports.
    func elementSpace(applicationID: String?) async throws -> IOSDeviceElementSpace? {
        let geometry = try await screenGeometry()
        let held = geometry.devicePhysicalOrientation ?? .portrait
        var viewport = geometry.viewportInScreenPoints
        if let applicationID, let root = try await applicationRootFrame(applicationID: applicationID),
           root.width > 0, root.height > 0,
           let rect = try? ScreenRect(x: root.minX, y: root.minY, width: root.width, height: root.height)
        {
            viewport = rect
        } else if viewport.width <= viewport.height, held == .landscapeLeft || held == .landscapeRight {
            return nil
        }
        return IOSDeviceElementSpace(uiViewport: viewport, held: held, scale: geometry.scale)
    }

    func applicationRootFrame(applicationID: String) async throws -> CGRect? {
        // The lock screen answers nothing a reader may use: refuse before any read, like the tree does.
        let (remoteAX, processLookup) = try await requireReadableAccessibility()
        let pid: UInt32
        do {
            guard let found = try await processLookup.processID(of: applicationID) else { return nil }
            pid = found
        } catch {
            Self.logger.debug(
                "physical device app process lookup for the UI space failed",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
        do {
            return try await remoteAX.withReader { reader in
                let root = try await reader.applicationRoot(pid: Int64(pid))
                return try await reader.node(root, parentIndex: nil, depth: 0)?.node.frame
            }
        } catch IOSDeviceAXReadError.noApplicationObject {
            return nil
        }
    }

    /// The point to act on for a grounded element, normalized to the UI's viewport, or `nil` when it is off screen.
    ///
    /// The simulator taps the activation point and never the frame's centre: on a Settings switch row the centre is
    /// the label and the tap toggles nothing. The phone's remote service reports no activation point (no attribute carries it), so `activationPointInScreenPoints` is `nil` and the **centre of the frame** is the
    /// honest fallback; it can be wrong on a switch row, and is the best the service gives. An activation point,
    /// should the mapper ever carry one, wins.
    static func elementPoint(of grounding: GroundedElement, in geometry: ScreenGeometry) -> NormalizedPoint? {
        IOSAccessibilityActivation.normalizedPoint(
            activation: elementActivation(of: grounding),
            frame: grounding.signature.frameInScreenPoints,
            in: geometry
        )
    }

    /// Where an element's point falls relative to the viewport, for a refusal that says where it is.
    static func elementPosition(of grounding: GroundedElement, in geometry: ScreenGeometry) -> (x: Double, y: Double)? {
        IOSAccessibilityActivation.normalizedPosition(activation: elementActivation(of: grounding), in: geometry)
    }

    /// The same point in points of the UI, exactly as the frame gives it (what the hit test asks).
    static func elementUIPoint(of grounding: GroundedElement) -> CGPoint? {
        elementActivation(of: grounding).map { CGPoint(x: $0.x, y: $0.y) }
    }

    private static func elementActivation(of grounding: GroundedElement) -> ScreenPoint? {
        if let activation = grounding.activationPointInScreenPoints { return activation }
        let frame = grounding.signature.frameInScreenPoints
        return try? ScreenPoint(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2)
    }

    /// What is on top at `point` (in points of the UI), whichever process draws it; `nil` when nothing accessible answers.
    func hitTestOccupant(atUIPoint point: CGPoint) async throws -> IOSDeviceAXNode? {
        // A hit test names whatever is drawn at the point, text included: a locked device must not answer it.
        let (remoteAX, _) = try await requireReadableAccessibility()
        return try await remoteAX.withReader { try await $0.hitTest(at: point) }
    }

    /// Converts a point in the UI's coordinate space to the point `remoteAXService` hit-test expects.
    /// On iOS 26 (`!supportsCommandRotation`) when the UI draws in landscape, `remoteAXService` returns element
    /// frames in UI landscape points but expects hit-test queries in portrait panel points (`(uiH - y, x)` for
    /// `landscapeLeft`, `(y, uiW - x)` for `landscapeRight`).
    func hitTestPoint(forUIPoint point: CGPoint, in space: IOSDeviceElementSpace) -> CGPoint {
        guard !supportsCommandRotation, space.uiIsLandscape else { return point }
        switch space.held {
        case .landscapeLeft:
            return CGPoint(x: space.uiViewport.height - (point.y - space.uiViewport.y), y: point.x - space.uiViewport.x)
        case .landscapeRight:
            return CGPoint(x: point.y - space.uiViewport.y, y: space.uiViewport.width - (point.x - space.uiViewport.x))
        default:
            return point
        }
    }

    /// The inverse of `hitTestPoint` for a frame the hit test answered: a landscape UI without command rotation is
    /// hit-tested in the panel's portrait space, so the occupant's frame comes back there and must be turned into
    /// points of the UI before it is compared with the touch point and the grounded frame.
    func uiRect(forHitTestRect rect: ScreenRect, in space: IOSDeviceElementSpace) -> ScreenRect? {
        guard !supportsCommandRotation, space.uiIsLandscape else { return rect }
        let viewport = space.uiViewport
        switch space.held {
        case .landscapeLeft:
            return try? ScreenRect(
                x: rect.y + viewport.x,
                y: viewport.y + viewport.height - (rect.x + rect.width),
                width: rect.height,
                height: rect.width
            )
        case .landscapeRight:
            return try? ScreenRect(
                x: viewport.x + viewport.width - (rect.y + rect.height),
                y: rect.x + viewport.y,
                width: rect.height,
                height: rect.width
            )
        default:
            return rect
        }
    }

    /// Whether what the hit test finds at `point` (in points of the UI) is the grounded element, its content or
    /// something on top of it. Nothing accessible there does not refute the element (a drawn control).
    func elementCoverage(
        of grounding: GroundedElement,
        atUIPoint point: CGPoint,
        in space: IOSDeviceElementSpace
    ) async throws -> ElementCoverage {
        TapHitTest.coverage(of: try await hitTestVerdict(of: grounding, atUIPoint: point, in: space))
    }

    /// The shared hit-test rule (`TapHitTest`) applied to what the phone answers at `point`.
    func hitTestVerdict(
        of grounding: GroundedElement,
        atUIPoint point: CGPoint,
        in space: IOSDeviceElementSpace
    ) async throws -> TapHitTest.Verdict {
        let queryPoint = hitTestPoint(forUIPoint: point, in: space)
        guard let occupant = try await hitTestOccupant(atUIPoint: queryPoint) else {
            Self.logger.debug("Hit-test found nothing accessible at the touch point; treating it as clear")
            return .clear
        }
        guard let answered = IOSDeviceElementReading.signature(of: occupant),
              let uiFrame = uiRect(forHitTestRect: answered.frameInScreenPoints, in: space)
        else {
            Self.logger.debug("Hit-test occupant has no readable frame; treating it as clear")
            return .clear
        }
        let signature = ElementSignature(
            role: answered.role,
            platformRole: answered.platformRole,
            accessibilityIdentifier: answered.accessibilityIdentifier,
            label: answered.label,
            value: answered.value,
            frameInScreenPoints: uiFrame
        )
        let touch: ScreenPoint
        do {
            touch = try ScreenPoint(x: point.x, y: point.y)
        } catch {
            Self.logger.debug(
                "Hit-test touch point is not a valid screen point; treating it as clear. code=\(error: error)"
            )
            return .clear
        }
        return TapHitTest.judge(
            grounding,
            occupant: signature,
            name: IOSDeviceElementReading.cause(of: occupant),
            at: touch,
            accessibilityProcessID: occupant.object.pid
        )
    }
}

/// The pure reading of nodes of the phone's tree as the element vocabulary: what a hit test found, the candidate a
/// field read-back matches, the focus and keyboard rules. Mirrors the mapper's conventions (role, text, platform
/// role), so a node reads the same here as in the snapshot the Runtime grounded in.
enum IOSDeviceElementReading {
    /// What a hit test found, in the form the Runtime compares against the grounded element.
    static func signature(of node: IOSDeviceAXNode) -> ElementSignature? {
        guard let frame = rect(node.frame) else { return nil }
        let role = IOSDeviceAccessibilityPerceptionMapper.role(of: node)
        return ElementSignature(
            role: role,
            platformRole: "automation:\(node.automationType)/role:\(node.role)",
            accessibilityIdentifier: nonEmpty(node.identifier),
            label: nonEmpty(node.label),
            value: isSecure(node, role) ? nil : nonEmpty(node.value.isEmpty ? node.valueDescription : node.value),
            frameInScreenPoints: frame
        )
    }

    /// What is on top, named for the caller: its label, else its identifier, else "an unnamed element".
    static func cause(of node: IOSDeviceAXNode) -> String {
        nonEmpty(node.label) ?? nonEmpty(node.identifier) ?? "an unnamed element"
    }

    /// A node as the shared targeting rules read it (`IOSAccessibilityFill`, `IOSAccessibilityCandidateMatching`):
    /// the role is the canonical one spelled as the accessibility role the shared rules map back to it.
    static func candidate(of node: IOSDeviceAXNode) -> IOSAccessibilityCandidate {
        let role = IOSDeviceAccessibilityPerceptionMapper.role(of: node)
        let secure = isSecure(node, role)
        let isTextEntry = [.textField, .secureTextField, .textArea, .searchField].contains(role)
        return IOSAccessibilityCandidate(
            role: accessibilityRole(of: role),
            label: nonEmpty(node.label),
            identifier: nonEmpty(node.identifier),
            value: secure ? nil : nonEmpty(node.value.isEmpty ? node.valueDescription : node.value),
            frameInScreenPoints: rect(node.frame),
            enabled: node.isEnabled,
            placeholder: nonEmpty(node.placeholder),
            secure: secure,
            focused: isTextEntry ? node.isFocused : nil
        )
    }

    /// The field a grounded element stands for, for the text paths that read it back.
    static func candidate(of grounding: GroundedElement) -> IOSAccessibilityCandidate {
        let signature = grounding.signature
        return IOSAccessibilityCandidate(
            role: accessibilityRole(of: signature.role),
            label: signature.label,
            identifier: signature.accessibilityIdentifier,
            value: signature.value,
            frameInScreenPoints: signature.frameInScreenPoints,
            activationPointInScreenPoints: grounding.activationPointInScreenPoints,
            enabled: grounding.enabled,
            placeholder: grounding.placeholder,
            secure: signature.role == .secureTextField,
            focused: grounding.focused
        )
    }

    static func surface(of walk: IOSDeviceAXWalk, geometry: ScreenGeometry) -> IOSAccessibilitySurface {
        IOSAccessibilitySurface(geometry: geometry, candidates: walk.nodes.map(candidate(of:)))
    }

    /// The system keyboard is on screen: the tree holds a key or the keyboard container.
    static func keyboardShown(in walk: IOSDeviceAXWalk) -> Bool {
        walk.nodes.contains {
            let role = IOSDeviceAccessibilityPerceptionMapper.role(of: $0)
            return role == .key || role == .keyboard
        }
    }

    /// A text entry holds focus that keys reach: it reports focus and the keyboard is on screen, or it is being
    /// edited (VoiceOver and a hardware keyboard keep the software keyboard away).
    static func textFocusHolder(in walk: IOSDeviceAXWalk) -> Bool {
        let keyboard = keyboardShown(in: walk)
        return walk.nodes.contains { node in
            guard isTextEntry(IOSDeviceAccessibilityPerceptionMapper.role(of: node)) else { return false }
            // UIKit sets `UIAccessibilityTraitIsEditing` (bit 21) on the active first responder even when
            // AXP attribute 28 (`isFocused`) reads false on iPad iOS 26.
            return IOSAccessibilityTextFocus.isEditing(node.traits) || (node.isFocused && keyboard)
        }
    }

    /// Keys typed now reach a focused field.
    static func focusEvident(in walk: IOSDeviceAXWalk) -> Bool {
        keyboardShown(in: walk) || walk.nodes.contains { node in
            isTextEntry(IOSDeviceAccessibilityPerceptionMapper.role(of: node))
                && IOSAccessibilityTextFocus.isEditing(node.traits)
        }
    }

    private static func isTextEntry(_ role: PerceptionRole) -> Bool {
        [.textField, .secureTextField, .textArea, .searchField].contains(role)
    }

    private static func isSecure(_ node: IOSDeviceAXNode, _ role: PerceptionRole) -> Bool {
        role == .secureTextField || node.traits & IOSDeviceAccessibilityPerceptionMapper.secureTraitBit != 0
    }

    /// The accessibility role name `IOSAccessibilityRoles.canonical` maps back to `role`.
    static func accessibilityRole(of role: PerceptionRole) -> String {
        switch role {
        case .application: "AXApplication"
        case .window: "AXWindow"
        case .button: "AXButton"
        case .text: "AXStaticText"
        case .textField: "AXTextField"
        case .secureTextField: "AXSecureTextField"
        case .textArea: "AXTextArea"
        case .searchField: "AXSearchField"
        case .switch: "AXSwitch"
        case .slider: "AXSlider"
        case .link: "AXLink"
        case .image: "AXImage"
        case .list: "AXList"
        case .listItem: "AXCell"
        case .scrollView: "AXScrollArea"
        case .tabBar: "AXTabGroup"
        case .tab: "AXTabButton"
        case .picker: "AXPicker"
        case .progressIndicator: "AXProgressIndicator"
        case .menu: "AXMenu"
        case .menuItem: "AXMenuItem"
        case .keyboard: "AXKeyboard"
        case .key: "AXKey"
        default: "AXGenericElement"
        }
    }

    private static func rect(_ frame: CGRect?) -> ScreenRect? {
        guard let frame, frame.width.isFinite, frame.height.isFinite, frame.minX.isFinite, frame.minY.isFinite else {
            return nil
        }
        return try? ScreenRect(x: frame.minX, y: frame.minY, width: max(frame.width, 0), height: max(frame.height, 0))
    }

    private static func nonEmpty(_ text: String) -> String? {
        text.isEmpty ? nil : text
    }
}
