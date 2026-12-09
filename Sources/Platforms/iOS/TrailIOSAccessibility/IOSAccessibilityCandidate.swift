import Foundation
import TrailRuntime

/// One element as the accessibility tree reports it, reduced to what targeting needs.
///
/// Deliberately not `TrailTools.AccessibilityNode`: the tree arrives through this seam so the
/// simulator and the physical-device providers share one targeting vocabulary.
public struct IOSAccessibilityCandidate: Sendable, Hashable {
    /// The raw platform role, e.g. `AXButton`, `AXCheckBox`.
    public let role: String?
    public let subrole: String?
    public let label: String?
    public let identifier: String?
    public let value: String?
    public let frameInScreenPoints: ScreenRect?
    /// Where UIKit itself would tap. Absent for an element that exposes none.
    public let activationPointInScreenPoints: ScreenPoint?
    public let enabled: Bool?
    /// What an empty field shows. Some fields report it as their value while empty.
    public let placeholder: String?
    /// Secure text entry. Its value is never read (it is `nil` here).
    public let secure: Bool
    /// `AXFocused`: the element has keyboard focus. For a text field, keys land in it.
    public let focused: Bool?

    public init(
        role: String? = nil,
        subrole: String? = nil,
        label: String? = nil,
        identifier: String? = nil,
        value: String? = nil,
        frameInScreenPoints: ScreenRect? = nil,
        activationPointInScreenPoints: ScreenPoint? = nil,
        enabled: Bool? = nil,
        placeholder: String? = nil,
        secure: Bool = false,
        focused: Bool? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.label = label
        self.identifier = identifier
        self.value = value
        self.frameInScreenPoints = frameInScreenPoints
        self.activationPointInScreenPoints = activationPointInScreenPoints
        self.enabled = enabled
        self.placeholder = placeholder
        self.secure = secure
        self.focused = focused
    }
}

public struct IOSAccessibilitySurface: Sendable, Hashable {
    public let geometry: ScreenGeometry
    public let candidates: [IOSAccessibilityCandidate]

    public init(geometry: ScreenGeometry, candidates: [IOSAccessibilityCandidate]) {
        self.geometry = geometry
        self.candidates = candidates
    }
}
