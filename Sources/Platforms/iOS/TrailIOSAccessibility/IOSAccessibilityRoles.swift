import Foundation
import TrailRuntime

/// The one mapping from an accessibility role to Trail's canonical role, for Perception and for
/// the role filter of a target alike: a role the snapshot shows is the role a query matches.
public enum IOSAccessibilityRoles {
    public static let secureTextFieldTraitBit: UInt64 = 1 << 24
    /// `UIAccessibilityTraitKeyboardKey`. Keys of the software keyboard carry it; the keyboard is
    /// part of the app's own tree (same process).
    public static let keyboardKeyTraitBit: UInt64 = 1 << 5
    /// `UIAccessibilityTraitLink`: SwiftUI `Link` is an `AXButton` that carries it.
    public static let linkTraitBit: UInt64 = 1 << 1
    /// `UIAccessibilityTraitUpdatesFrequently`: what an activity or progress indicator reports
    /// as an `AXGenericElement` with no role description.
    public static let updatesFrequentlyTraitBit: UInt64 = 1 << 9

    /// The trait-driven part of the mapping, as a pure function over a base role and the traits:
    /// what the simulator (AX role strings) and the physical device (`XCUIElementType`) both apply
    /// after choosing a base role. Secure fields take precedence over other traits.
    ///
    /// - Parameters:
    ///   - isSecureTextField: the element is a secure text field by subrole.
    ///   - isGenericElement: the platform role is the generic container (`AXGenericElement`,
    ///     `XCUIElementType.other`); only that role becomes a progress indicator by trait.
    public static func applyingTraits(
        to base: PerceptionRole,
        isSecureTextField: Bool = false,
        isGenericElement: Bool = false,
        traitsRaw: UInt64?
    ) -> PerceptionRole {
        if base == .secureTextField || isSecureTextField || (traitsRaw ?? 0) & secureTextFieldTraitBit != 0 {
            return .secureTextField
        }
        if let traitsRaw, traitsRaw & keyboardKeyTraitBit != 0 { return .key }
        if let traitsRaw {
            if base == .button, traitsRaw & linkTraitBit != 0 { return .link }
            if isGenericElement, traitsRaw & updatesFrequentlyTraitBit != 0 {
                return .progressIndicator
            }
        }
        return base
    }

    public static func canonical(
        role: String?,
        subrole: String?,
        traitsRaw: UInt64? = nil
    ) -> PerceptionRole {
        applyingTraits(
            to: base(role: role),
            isSecureTextField: subrole == "AXSecureTextField",
            isGenericElement: role == "AXGenericElement",
            traitsRaw: traitsRaw
        )
    }

    /// The role before any trait or subrole is considered.
    static func base(role: String?) -> PerceptionRole {
        switch role {
        case "AXApplication": return .application
        case "AXWindow": return .window
        case "AXButton": return .button
        case "AXStaticText", "AXHeading": return .text
        case "AXTextField": return .textField
        case "AXSecureTextField": return .secureTextField
        case "AXTextArea": return .textArea
        case "AXSearchField": return .searchField
        case "AXCheckBox", "AXSwitch", "AXToggle": return .switch
        case "AXSlider": return .slider
        case "AXLink": return .link
        case "AXImage": return .image
        case "AXList", "AXTable", "AXOutline", "AXCollection": return .list
        case "AXCell", "AXRow": return .listItem
        case "AXScrollArea": return .scrollView
        case "AXTabGroup": return .tabBar
        case "AXRadioButton", "AXTabButton": return .tab
        case "AXPopUpButton", "AXComboBox", "AXPicker": return .picker
        case "AXProgressIndicator", "AXBusyIndicator": return .progressIndicator
        case "AXMenu": return .menu
        case "AXMenuItem": return .menuItem
        case "AXKeyboard": return .keyboard
        case "AXKey": return .key
        default: return .other
        }
    }
}
