import Foundation
import TrailIOSAccessibility
import TrailRuntime

/// Turns one walk of the remote accessibility service into the platform observation the Runtime builds a
/// `PerceptionSnapshot` from. Pure. Frames stay in the UI's own space, like the simulator's;
/// the conversion to the HID panel is `IOSDeviceAXCoordinates`, applied by the element tap.
public enum IOSDeviceAccessibilityPerceptionMapper {
    /// `UIAccessibilityTraitHeader`.
    static let headerTraitBit: UInt64 = 1 << 16
    /// The secure-text trait of the remote service: the value of such a field is never read out.
    static let secureTraitBit = IOSAccessibilityRoles.secureTextFieldTraitBit
    /// The remote service's `scrollable` trait (`AccessibilityTraitVocabulary`, bit 33): set on the elements
    /// inside a scrolling area, not on the area. The service sends no scroll-view node for a list (measured on
    /// Ajustes, iOS 27.3: a flat list under the app's group), so the area is the parent the trait starts under.
    static let scrollableTraitBit: UInt64 = 1 << 33

    static func observation(
        _ walk: IOSDeviceAXWalk,
        applicationID: String,
        geometry: ScreenGeometry,
        systemOwner: String? = nil
    ) throws -> PlatformPerceptionObservation {
        guard let root = walk.nodes.first, root.parentIndex == nil else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iPhone's accessibility tree has no root element.",
                retryable: true)
        }
        var textClipped = false
        var keyboardVisible = false
        let scrollAreas = Self.scrollAreas(walk.nodes)
        let nodes: [PlatformPerceptionNode] = try walk.nodes.enumerated().map { offset, node in
            var role = Self.role(of: node)
            if offset == 0, let systemOwner, !systemOwner.isEmpty { role = .window }
            if role == .key || role == .keyboard { keyboardVisible = true }
            let secure = role == .secureTextField || node.traits & secureTraitBit != 0
            let isTextEntry = [.textField, .secureTextField, .textArea, .searchField].contains(role)
            let value = node.value.isEmpty ? node.valueDescription : node.value
            var frame = try Self.rect(node.frame)
            if offset == 0, role == .window, frame.isEmpty { frame = geometry.viewportInScreenPoints }
            return PlatformPerceptionNode(
                index: offset,
                parentIndex: node.parentIndex,
                role: role,
                platformRole: "automation:\(node.automationType)/role:\(node.role)",
                accessibilityIdentifier: Self.clip(node.identifier, &textClipped),
                label: Self.clip(node.label, &textClipped),
                title: nil,
                value: secure ? nil : Self.clip(value, &textClipped),
                placeholder: Self.clip(node.placeholder, &textClipped),
                frameInScreenPoints: frame,
                enabled: node.isEnabled,
                // Keyboard focus is only known to mean something on a text field.
                focused: isTextEntry ? (node.isFocused || IOSAccessibilityTextFocus.isEditing(node.traits)) : nil,
                selected: node.isSelected,
                heading: node.traits & headerTraitBit != 0 ? true : nil,
                systemOwner: offset == 0 && role == .window ? systemOwner : nil,
                scrollable: Self.isScrollContainer(node) || scrollAreas.contains(offset) ? true : nil,
                // The service gives no activation point: input uses the frame's centre.
                activationPointInScreenPoints: nil,
                accessibilityHint: role == .button && !node.help.isEmpty
                    && node.help.utf8.count <= PerceptionLimits.maximumTextBytes
                    ? ElementAccessibilityHint(text: node.help, processID: node.object.pid)
                    : nil)
        }
        var reasons: [String] = []
        if let truncation = walk.truncation { reasons.append(truncation.rawValue) }
        if textClipped { reasons.append("text_limit") }
        let reason = reasons.isEmpty ? nil : reasons.joined(separator: ",")
        return PlatformPerceptionObservation(
            applicationID: applicationID, geometry: geometry, nodes: nodes, truncated: reason != nil,
            truncationReason: reason, keyboardVisible: keyboardVisible)
    }

    /// Canonical role: the public `XCUIElementType` first, then the trait overrides both platforms share.
    static func role(of node: IOSDeviceAXNode) -> PerceptionRole {
        let type = IOSAutomationElementType(rawValue: node.automationType)
        return IOSAccessibilityRoles.applyingTraits(
            to: type?.canonicalRole ?? .other,
            isSecureTextField: type == .secureTextField,
            isGenericElement: type == .other,
            traitsRaw: node.traits)
    }

    /// The parents a `scrollable`-trait run starts under: each element with the trait whose parent lacks it marks
    /// that parent as the scrolling area.
    static func scrollAreas(_ nodes: [IOSDeviceAXNode]) -> Set<Int> {
        var areas: Set<Int> = []
        for node in nodes where node.traits & scrollableTraitBit != 0 {
            guard let parent = node.parentIndex, nodes.indices.contains(parent),
                nodes[parent].traits & scrollableTraitBit == 0
            else { continue }
            areas.insert(parent)
        }
        return areas
    }

    private static func isScrollContainer(_ node: IOSDeviceAXNode) -> Bool {
        switch IOSAutomationElementType(rawValue: node.automationType) {
        case .scrollView, .table, .collectionView, .webView: true
        default: false
        }
    }

    private static func rect(_ frame: CGRect?) throws -> ScreenRect {
        guard let frame, frame.width.isFinite, frame.height.isFinite, frame.minX.isFinite, frame.minY.isFinite else {
            return try ScreenRect(x: 0, y: 0, width: 0, height: 0)
        }
        return try ScreenRect(
            x: frame.minX, y: frame.minY, width: max(frame.width, 0), height: max(frame.height, 0))
    }

    /// Bounds a field to Perception's per-field limit on a UTF-8 boundary.
    private static func clip(_ text: String, _ clipped: inout Bool) -> String? {
        guard !text.isEmpty else { return nil }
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
