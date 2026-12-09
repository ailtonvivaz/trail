import Foundation
import TrailTools

/// Heading and check state decoded from what AXPTranslator already returns for an element.
///
/// Nothing here asks the guest for anything new: `AXRole`, `AXSubrole` and `AXTraits` are read
/// for every node anyway, and `AXValue` is the value the tree already reads when it is proven safe.
/// A flag stays `nil` when the element gives no evidence either way, so "not observed" is never
/// confused with "observed false".
public struct IOSAccessibilitySemanticFlags: Equatable, Sendable {
    public let heading: Bool?
    public let checkable: Bool?
    public let checked: Bool?

    /// Roles UIKit reports for a two-state control. `AXRadioButton` is left out on purpose: iOS
    /// uses it for segments and tabs, whose state is already `selected`, not a check.
    public static let checkableRoles: Set<String> = ["AXCheckBox", "AXSwitch", "AXToggle"]

    public init(heading: Bool?, checkable: Bool?, checked: Bool?) {
        self.heading = heading
        self.checkable = checkable
        self.checked = checked
    }

    public init(role: String?, subrole: String?, traitsRaw: UInt64?, rawValue: Any?) {
        let headingRole = role == "AXHeading"
        let checkableRole = [role, subrole].contains { $0.map(Self.checkableRoles.contains) == true }
        if let traitsRaw {
            heading = headingRole || traitsRaw & AccessibilityLimits.headerTraitBit != 0
            checkable = checkableRole
                || traitsRaw & AccessibilityLimits.toggleButtonTraitBit != 0
        } else {
            heading = headingRole ? true : nil
            checkable = checkableRole ? true : nil
        }
        checked = checkable == true ? Self.checkState(rawValue) : nil
    }

    /// A switch or check box answers `AXValue` with 1 or 0. Anything else is not a check state
    /// this code has seen, so it stays unobserved instead of being guessed.
    public static func checkState(_ value: Any?) -> Bool? {
        if let number = value as? NSNumber {
            switch number.intValue {
            case 0: return false
            case 1: return true
            default: return nil
            }
        }
        switch value as? String {
        case "0": return false
        case "1": return true
        default: return nil
        }
    }
}
