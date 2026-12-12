import AppKit
import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulatorTools

@Suite("iOS accessibility tree view")
struct IOSAccessibilityTreeViewTests {
    @Test("The automation view is XCTest's client type; the assistive one keeps the translator's")
    func clientTypes() {
        #expect(IOSAccessibilityTreeView.automation.clientType == 2)
        #expect(IOSAccessibilityTreeView.assistive.clientType == nil)
    }

    @Test("Only the assistive view recovers children by probing")
    func probing() {
        #expect(IOSAccessibilityTreeView.assistive.recoversChildrenByProbing)
        #expect(!IOSAccessibilityTreeView.automation.recoversChildrenByProbing)
    }

    @Test("Under a whole element only controls are kept: a button's text goes, a nested button stays")
    func wholeElements() {
        let view = IOSAccessibilityTreeView.automation
        for role in ["AXButton", "AXStaticText", "AXHeading", "AXTextField", "AXRadioButton"] {
            #expect(view.makesWhole(role: role), "\(role)")
        }
        for role in ["AXGroup", "AXScrollArea", "AXApplication", "AXImage", nil] {
            #expect(!view.makesWhole(role: role), "\(role ?? "nil")")
        }
        #expect(view.keeps(role: "AXStaticText", insideWhole: false))
        #expect(!view.keeps(role: "AXStaticText", insideWhole: true))
        #expect(!view.keeps(role: "AXImage", insideWhole: true))
        #expect(!view.keeps(role: "AXGroup", insideWhole: true))
        #expect(view.keeps(role: "AXButton", insideWhole: true))
        #expect(view.keeps(role: "AXLink", insideWhole: true))
        // A control repeating its whole's label is the same control drawn twice.
        #expect(!view.keeps(role: "AXButton", label: "Explorar", insideWhole: true, wholeLabel: "Explorar"))
        #expect(view.keeps(role: "AXButton", label: "Ditado", insideWhole: true, wholeLabel: "Mapas da Apple"))
        #expect(view.keeps(role: "AXButton", label: "Explorar", insideWhole: false, wholeLabel: "Explorar"))
        #expect(view.keeps(role: "AXButton", label: "", insideWhole: true, wholeLabel: ""))
        // The inner one alone carries the testID: it stays, the id must keep resolving.
        #expect(view.keeps(
            role: "AXButton", label: "Continuar", identifier: "checkout.continue",
            insideWhole: true, wholeLabel: "Continuar", wholeIdentified: false
        ))
        #expect(!view.keeps(
            role: "AXButton", label: "Casa, Adicionar", identifier: "IconImage-TitleLabel",
            insideWhole: true, wholeLabel: "Casa, Adicionar", wholeIdentified: true
        ))
        let assistive = IOSAccessibilityTreeView.assistive
        #expect(assistive.keeps(role: "AXStaticText", insideWhole: true))
        #expect(!assistive.makesWhole(role: "AXButton"))
        // An unnamed button wrapper carries no label of its own, so it must not swallow its
        // children's text in the automation tree.
        #expect(!view.makesWhole(role: "AXButton", label: nil))
        #expect(!view.makesWhole(role: "AXButton", label: ""))
        #expect(!view.makesWhole(role: "AXButton", label: "   "))
        #expect(view.makesWhole(role: "AXButton", label: "Continuar"))
        #expect(view.makesWhole(role: "AXTextField", label: nil))
        // The same for an unnamed static text that wraps a whole screen.
        #expect(!view.makesWhole(role: "AXStaticText", label: nil))
        #expect(!view.makesWhole(role: "AXHeading", label: ""))
        #expect(view.makesWhole(role: "AXStaticText", label: "Total"))
    }

    @Test("A simulator setter stays on its original editor even if the keyboard moves during dispatch")
    func boundSetter() throws {
        let first = Field("old")
        let second = Field("keep")
        var focus = first
        first.beforeWrite = { focus = second }
        #expect(throws: TrailError.self) {
            try IOSSimulatorFieldWrite.replace("new", on: first) {
                guard focus === first else { throw TrailError(code: .targetNotActionable, message: "Focus moved.") }
                return first.text
            }
        }
        #expect(first.text == "new")
        #expect(second.text == "keep")
        #expect(first.writes == ["new"])
        #expect(second.writes == [])
    }

    @Test("An ignored setter leaves one uncertain attempt and a read-only field sees none", arguments: [true, false])
    func refusesSilentFailure(writable: Bool) throws {
        let field = Field("old")
        field.writable = writable
        field.ignore = true
        do {
            try IOSSimulatorFieldWrite.replace("new", on: field) { field.text }
            Issue.record("The editor ignored the write.")
        } catch let error as TrailError {
            #expect(error.code == (writable ? .actionOutcomeUnknown : .inputUnsupported))
        }
        #expect(field.text == "old")
        #expect(field.writes == (writable ? ["new"] : []))
    }

    private final class Field: NSObject {
        var text: String
        var writable = true
        var ignore = false
        var writes: [String] = []
        var beforeWrite: (() -> Void)?

        init(_ value: String) { text = value }

        override func accessibilityIsAttributeSettable(_ attribute: NSAccessibility.Attribute) -> Bool {
            writable && attribute.rawValue == "AXValue"
        }

        override func accessibilitySetValue(_ value: Any?, forAttribute attribute: NSAccessibility.Attribute) {
            guard let value = value as? String else { return }
            beforeWrite?()
            writes.append(value)
            if !ignore && attribute.rawValue == "AXValue" { text = value }
        }
    }

    @Test("Clearing the AXPTranslator element cache empties mutable caches and ignores absent ones")
    func clearsTranslatorElementCache() {
        final class FakeTranslator: NSObject {
            @objc var fakeElementCache: AnyObject?
            init(cache: AnyObject?) { self.fakeElementCache = cache }
        }
        let cache = NSMutableDictionary(dictionary: ["uid-1": "stale-button", "uid-2": "stale-tab"])
        let translator = FakeTranslator(cache: cache)
        #expect(IOSSimulatorAccessibilityTranslatorCache.clear(on: translator) == 2)
        #expect(cache.count == 0)
        #expect(IOSSimulatorAccessibilityTranslatorCache.clear(on: translator) == 0)
        // Missing or non-mutable cache never crashes.
        #expect(IOSSimulatorAccessibilityTranslatorCache.clear(on: NSObject()) == nil)
        #expect(IOSSimulatorAccessibilityTranslatorCache.clear(on: FakeTranslator(cache: NSDictionary(dictionary: ["a": "b"]))) == nil)
    }

    @Test("The automation view probes only a big empty container (a web view's process boundary)")
    func probesEmptyContainer() throws {
        let view = IOSAccessibilityTreeView.automation
        let screen = try ScreenRect(x: 0, y: 0, width: 402, height: 874)
        #expect(view.probesEmptyContainer(role: "AXGroup", childCount: 0, frame: screen, viewport: screen))
        #expect(!view.probesEmptyContainer(role: "AXGroup", childCount: 2, frame: screen, viewport: screen))
        #expect(!view.probesEmptyContainer(
            role: "AXGroup", childCount: 0, frame: try ScreenRect(x: 0, y: 0, width: 40, height: 40), viewport: screen
        ))
        #expect(!view.probesEmptyContainer(role: "AXButton", childCount: 0, frame: screen, viewport: screen))
        #expect(!IOSAccessibilityTreeView.assistive.probesEmptyContainer(role: "AXGroup", childCount: 0, frame: screen, viewport: screen))
    }

    @Test("A scroll indicator is told from a slider by its place along the scroll area's edge")
    func scrollIndicators() throws {
        let view = IOSAccessibilityTreeView.automation
        let area = try ScreenRect(x: 41, y: 258, width: 320, height: 194)
        // Measured in Maps: vertical and horizontal indicators.
        let vertical = try ScreenRect(x: 328, y: 258, width: 30, height: 194)
        let horizontal = try ScreenRect(x: 41, y: 419, width: 320, height: 30)
        #expect(view.isScrollIndicator(role: "AXSlider", frame: vertical, parentRole: "AXScrollArea", parentFrame: area))
        // The app named it: a real slider wherever it sits.
        #expect(!view.isScrollIndicator(
            role: "AXSlider", identifier: "player.scrubber", frame: vertical, parentRole: "AXScrollArea", parentFrame: area
        ))
        #expect(view.isScrollIndicator(role: "AXSlider", frame: horizontal, parentRole: "AXScrollArea", parentFrame: area))
        // Measured in a production app: inset at both ends, against the bottom edge.
        let appArea = try ScreenRect(x: 0, y: 62, width: 402, height: 778)
        let appIndicator = try ScreenRect(x: 28, y: 807, width: 346, height: 30)
        #expect(view.isScrollIndicator(role: "AXSlider", frame: appIndicator, parentRole: "AXScrollArea", parentFrame: appArea))
        // A real slider in the content: not against the area's edge.
        let slider = try ScreenRect(x: 60, y: 300, width: 260, height: 30)
        #expect(!view.isScrollIndicator(role: "AXSlider", frame: slider, parentRole: "AXScrollArea", parentFrame: area))
        // Measured in Maps' sheet and Settings: the parent is a plain group.
        let sheet = try ScreenRect(x: 8, y: 489, width: 386, height: 377)
        let sheetVertical = try ScreenRect(x: 362, y: 525, width: 29, height: 289)
        let sheetHorizontal = try ScreenRect(x: 60, y: 834, width: 282, height: 29)
        #expect(view.isScrollIndicator(role: "AXSlider", frame: sheetVertical, parentRole: "AXGroup", parentFrame: sheet))
        #expect(view.isScrollIndicator(role: "AXSlider", frame: sheetHorizontal, parentRole: "AXGroup", parentFrame: sheet))
        let settings = try ScreenRect(x: 0, y: 0, width: 402, height: 874)
        let settingsVertical = try ScreenRect(x: 369, y: 116, width: 30, height: 696)
        #expect(view.isScrollIndicator(role: "AXSlider", frame: settingsVertical, parentRole: "AXGroup", parentFrame: settings))
        // A slider in its own row sits near the row's bottom but the row is barely thicker.
        let row = try ScreenRect(x: 16, y: 300, width: 370, height: 44)
        let rowSlider = try ScreenRect(x: 60, y: 307, width: 300, height: 30)
        // A declared scroll area: a thin carousel, and a bar inset under the sheet's header.
        let carousel = try ScreenRect(x: 24, y: 744, width: 354, height: 72)
        let carouselBar = try ScreenRect(x: 28, y: 783, width: 346, height: 30)
        #expect(view.isScrollIndicator(role: "AXSlider", frame: carouselBar, parentRole: "AXScrollArea", parentFrame: carousel))
        #expect(!view.isScrollIndicator(role: "AXSlider", frame: carouselBar, parentRole: "AXGroup", parentFrame: carousel))
        let modes = try ScreenRect(x: 8, y: 595, width: 386, height: 271)
        let modesBar = try ScreenRect(x: 362, y: 662, width: 29, height: 152)
        #expect(view.isScrollIndicator(role: "AXSlider", frame: modesBar, parentRole: "AXScrollArea", parentFrame: modes))
        // Keyboard up: the area reads to the screen's bottom, the bar sits at its cards' bottom.
        let stretched = try ScreenRect(x: 24, y: 502, width: 354, height: 372)
        let cards = try ScreenRect(x: 24, y: 502, width: 884, height: 72)
        let raisedBar = try ScreenRect(x: 62, y: 541, width: 278, height: 30)
        #expect(view.isScrollIndicator(
            role: "AXSlider", frame: raisedBar, parentRole: "AXScrollArea", parentFrame: stretched, contentFrame: cards
        ))
        #expect(!view.isScrollIndicator(role: "AXSlider", frame: raisedBar, parentRole: "AXScrollArea", parentFrame: stretched))
        // Right to left: the vertical bar against the leading edge.
        let rtlBar = try ScreenRect(x: 3, y: 116, width: 30, height: 696)
        #expect(view.isScrollIndicator(role: "AXSlider", frame: rtlBar, parentRole: "AXGroup", parentFrame: settings))
        #expect(!view.isScrollIndicator(role: "AXSlider", frame: rowSlider, parentRole: "AXGroup", parentFrame: row))
        #expect(!view.isScrollIndicator(role: "AXButton", frame: vertical, parentRole: "AXScrollArea", parentFrame: area))
        #expect(!IOSAccessibilityTreeView.assistive.isScrollIndicator(
            role: "AXSlider", frame: vertical, parentRole: "AXScrollArea", parentFrame: area
        ))
    }
}
