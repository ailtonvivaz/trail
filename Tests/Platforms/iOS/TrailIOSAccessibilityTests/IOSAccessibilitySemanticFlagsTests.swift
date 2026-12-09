import Foundation
import Testing
import TrailTools
@testable import TrailIOSAccessibility

struct IOSAccessibilitySemanticFlagsTests {
    private typealias Flags = IOSAccessibilitySemanticFlags

    @Test("Trait bits match the iOS SDK values")
    func sdkBits() {
        // Printed from UIKit (Xcode 27.2): header 65536, toggleButton 9007199254740992.
        #expect(AccessibilityLimits.headerTraitBit == 65_536)
        #expect(AccessibilityLimits.toggleButtonTraitBit == 9_007_199_254_740_992)
    }

    @Test("Header trait or AXHeading role mark a heading")
    func heading() {
        let header = Flags(role: "AXStaticText", subrole: nil, traitsRaw: 1 << 16 | 1 << 6, rawValue: nil)
        #expect(header == Flags(heading: true, checkable: false, checked: nil))

        let role = Flags(role: "AXHeading", subrole: nil, traitsRaw: nil, rawValue: nil)
        #expect(role.heading == true)

        let plain = Flags(role: "AXStaticText", subrole: nil, traitsRaw: 1 << 6, rawValue: nil)
        #expect(plain.heading == false)
    }

    @Test("Without traits nothing is observed but an explicit role")
    func unobserved() {
        let flags = Flags(role: "AXStaticText", subrole: nil, traitsRaw: nil, rawValue: "Hello")
        #expect(flags == Flags(heading: nil, checkable: nil, checked: nil))
    }

    @Test("A switch reports its check state from AXValue")
    func switchState() {
        let on = Flags(role: "AXCheckBox", subrole: "AXToggle", traitsRaw: 1 << 53, rawValue: NSNumber(value: 1))
        #expect(on == Flags(heading: false, checkable: true, checked: true))

        let off = Flags(role: "AXCheckBox", subrole: nil, traitsRaw: 0, rawValue: "0")
        #expect(off == Flags(heading: false, checkable: true, checked: false))

        let toggleTrait = Flags(role: "AXButton", subrole: nil, traitsRaw: 1 << 53 | 1, rawValue: nil)
        #expect(toggleTrait == Flags(heading: false, checkable: true, checked: nil))

        let noTraits = Flags(role: "AXSwitch", subrole: nil, traitsRaw: nil, rawValue: 1)
        #expect(noTraits == Flags(heading: nil, checkable: true, checked: true))
    }

    @Test("Values that are not a check state stay unobserved")
    func unknownValues() {
        let weird = Flags(role: "AXCheckBox", subrole: nil, traitsRaw: 0, rawValue: "mixed")
        #expect(weird.checked == nil)
        let two = Flags(role: "AXCheckBox", subrole: nil, traitsRaw: 0, rawValue: NSNumber(value: 2))
        #expect(two.checked == nil)
    }

    @Test("Only checkable nodes carry a check state; radio buttons are selection, not check")
    func checkedNeedsCheckable() {
        let button = Flags(role: "AXButton", subrole: nil, traitsRaw: 1, rawValue: "1")
        #expect(button == Flags(heading: false, checkable: false, checked: nil))

        let radio = Flags(role: "AXRadioButton", subrole: nil, traitsRaw: 1 << 3, rawValue: 1)
        #expect(radio.checkable == false)
        #expect(radio.checked == nil)
    }

    @Test("The node built from the flags satisfies the tree contract")
    func nodeContract() throws {
        let flags = Flags(role: "AXCheckBox", subrole: nil, traitsRaw: 0, rawValue: 1)
        let node = try AccessibilityNode(
            index: 0,
            depth: 0,
            role: "AXCheckBox",
            value: "1",
            heading: flags.heading,
            checkable: flags.checkable,
            checked: flags.checked
        )
        #expect(node.checked == true)
    }
}
