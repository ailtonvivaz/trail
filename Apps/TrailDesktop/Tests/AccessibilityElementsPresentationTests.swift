import AppKit
import Foundation
import Testing
import TrailClient
import TrailMirror
@testable import TrailDesktop

@Suite("Accessibility elements presentation")
struct AccessibilityElementsPresentationTests {
    @Test("Named and unnamed traits remain ordered and lossless")
    func traitProjection() {
        let rawValue = (UInt64(1) << 0)
            | (UInt64(1) << 3)
            | (UInt64(1) << 26)
            | (UInt64(1) << 53)
        let presentation = AccessibilityTraitsPresentation(
            traits: DesktopIOSAccessibilityTraits(rawValue: rawValue)
        )

        #expect(presentation.items.map(\.bit) == [0, 3, 26, 53])
        #expect(presentation.items.map(\.name) == ["button", "selected", nil, "toggleButton"])
        #expect(presentation.items.filter(\.isUnknown).map(\.bit) == [26])
        #expect(presentation.items.last?.availability == .sdk)
    }

    @Test("An observed zero mask is distinct from absent metadata")
    func zeroTraitMask() {
        let presentation = AccessibilityTraitsPresentation(
            traits: DesktopIOSAccessibilityTraits(rawValue: 0)
        )

        #expect(presentation.items.isEmpty)
    }

    /// Masks read from Fixtures › Accessibility › Good on iOS 26.2.
    @Test(
        "Masks measured on device decode to Apple's names",
        arguments: [
            ([0, 27, 33], ["button", "backButton", "scrollable"]),
            ([0, 3, 28, 33], ["button", "selected", "tabButton", "scrollable"]),
            ([18, 33, 37], ["textEntry", "scrollable", "textOperationsAvailable"]),
        ]
    )
    func measuredMasks(bits: [Int], names: [String]) {
        let raw = bits.reduce(UInt64(0)) { $0 | (UInt64(1) << $1) }
        let traits = DesktopIOSAccessibilityTraits(rawValue: raw)

        #expect(traits.items.map(\.name) == names)
        #expect(traits.unknownMask == 0)
    }

    @Test("Scrollable is shown but is the only bit marked as no signal")
    func scrollableIsNotASignal() throws {
        let presentation = AccessibilityTraitsPresentation(
            traits: DesktopIOSAccessibilityTraits(rawValue: (UInt64(1) << 0) | (UInt64(1) << 33))
        )

        let scrollable = try #require(presentation.items.last)
        #expect(scrollable.name == "scrollable")
        #expect(!scrollable.isSignal)
        #expect(presentation.items.first?.isSignal == true)
        #expect(
            DesktopIOSAccessibilityTraitTable.definitions.filter { !$0.isSignal }.map(\.bit) == [33]
        )
    }

    @Test("The table matches the iOS 26.2 measurement bit for bit")
    func tableIntegrity() {
        let definitions = DesktopIOSAccessibilityTraitTable.definitions
        let bits = definitions.map(\.bit)

        #expect(bits == bits.sorted())
        #expect(Set(bits).count == bits.count)
        #expect(Set(definitions.map(\.name)).count == definitions.count)
        #expect(bits.allSatisfy { (0..<UInt64.bitWidth).contains($0) })
        // Bits without a name in the measured runtime: never invent one.
        let unnamed = (0..<UInt64.bitWidth).filter { DesktopIOSAccessibilityTraitTable.byBit[$0] == nil }
        #expect(unnamed == [26, 29, 42, 43, 44, 47, 49, 51, 54, 55, 57] + Array(59..<64))
        // The 19 symbols in the iOS SDK (`UIKit.tbd`); the rest exist only in the runtime.
        #expect(
            definitions.filter { $0.availability == .sdk }.map(\.bit)
                == Array(0...16) + [46, 53]
        )
        #expect(DesktopIOSAccessibilityTraitTable.byBit[53]?.aliases == ["toggle"])
        #expect(DesktopIOSAccessibilityTraitTable.byBit[8]?.aliases == [])
    }

    @Test("Every trait and role icon exists") @MainActor
    func symbolsExist() {
        let names = DesktopIOSAccessibilityTraitTable.definitions.map(\.systemImage)
            + [DesktopIOSAccessibilityTraitTable.unknownSystemImage]
            + AccessibilityElementRole.allCases.map(\.symbol)
            + PerceptionRole.allCases.map(\.symbol)
        #expect(names.filter { DeviceSymbol.menuImage($0) == nil } == [])
    }

    @Test("The icon follows the role Trail reads, whatever name the platform gives it")
    func iconFollowsTheRole() {
        func icon(_ role: AccessibilityElementRole, named native: String, secure: Bool = false, heading: Bool? = nil) -> String {
            let node = DesktopAccessibilityNode(
                index: 0, parentIndex: nil, depth: 0, role: native, canonicalRole: role, subrole: nil, label: "Page 1 of 2",
                identifier: nil, value: nil, help: nil, placeholder: nil, roleDescription: nil, frame: nil, enabled: nil,
                focused: nil, selected: nil, heading: heading, secure: secure
            )
            return AccessibilityElementTree(node: node, children: []).systemImage
        }

        #expect(icon(.slider, named: "AXSlider") == "trail.slider")
        #expect(icon(.slider, named: "android.widget.SeekBar") == "trail.slider")
        #expect(icon(.radioButton, named: "AXRadioButton") == "trail.radio")
        #expect(icon(.textField, named: "AXTextField", secure: true) == "trail.secure-field")
        #expect(icon(.text, named: "AXHeading", heading: true) == "trail.title")
        #expect(icon(.group, named: "AXGroup") == "trail.group")
    }

    @Test("Search finds Apple names, spaced words and aliases")
    func traitSearch() {
        func node(_ bits: [Int]) -> DesktopAccessibilityNode {
            DesktopAccessibilityNode(
                index: 0,
                parentIndex: nil,
                depth: 0,
                role: nil,
                subrole: nil,
                label: nil,
                identifier: nil,
                value: nil,
                help: nil,
                placeholder: nil,
                roleDescription: nil,
                frame: nil,
                enabled: nil,
                focused: nil,
                selected: nil,
                traitsRaw: bits.reduce(UInt64(0)) { $0 | (UInt64(1) << $1) },
                secure: false
            )
        }

        #expect(node([27]).matches(query: "backButton"))
        #expect(node([27]).matches(query: "back button"))
        #expect(node([53]).matches(query: "toggle"))
        #expect(node([8]).matches(query: "disabled"))
        #expect(node([26]).matches(query: "unknown bit:26"))
        #expect(!node([0]).matches(query: "backButton"))
    }

    @Test("New visible labels use the expected String Catalog keys")
    func localizationKeys() {
        #expect(
            LocalizedStringResource("accessibility.element.traits").key
                == "accessibility.element.traits"
        )
        #expect(
            LocalizedStringResource("accessibility.setting.note").key
                == "accessibility.setting.note"
        )
        #expect(
            LocalizedStringResource("accessibility.element.trait.not_a_signal").key
                == "accessibility.element.trait.not_a_signal"
        )
        let items = AccessibilityTraitsPresentation(
            traits: DesktopIOSAccessibilityTraits(
                rawValue: (UInt64(1) << 0) | (UInt64(1) << 18) | (UInt64(1) << 26)
            )
        ).items
        #expect(items.map(\.helpKey.key) == [
            "accessibility.element.trait.sdk %lld",
            "accessibility.element.trait.private %lld",
            "accessibility.element.trait.unnamed %lld",
        ])
    }
}
