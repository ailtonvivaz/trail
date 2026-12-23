import SwiftUI
import Testing
import TrailClient
@testable import TrailMirror

@Suite("Screen reader Quick Nav")
struct ScreenReaderQuickNavTests {
    private typealias Outcome = ScreenReaderQuickNav.Outcome

    @Test("One arrow runs its command when it is released", arguments: [
        (ScreenReaderArrow.right, ScreenReaderCommand.next), (.left, .previous), (.up, .rotorUp), (.down, .rotorDown),
    ])
    func singleArrow(arrow: ScreenReaderArrow, command: ScreenReaderCommand) {
        var quickNav = ScreenReaderQuickNav()
        #expect(quickNav.pressed(arrow, modifiers: [], isOn: true) == .taken)
        #expect(quickNav.pressed(arrow, modifiers: [], isOn: true) == .taken, "The key repeats while held")
        #expect(quickNav.released(arrow, isOn: true) == .run(command))
    }

    @Test("Two arrows together run one command and their releases run nothing", arguments: [
        ([ScreenReaderArrow.up, .right], ScreenReaderCommand.rotorNext), ([.right, .up], .rotorNext),
        ([.up, .left], .rotorPrevious), ([.up, .down], .activate), ([.down, .up], .activate),
    ])
    func chord(arrows: [ScreenReaderArrow], command: ScreenReaderCommand) {
        var quickNav = ScreenReaderQuickNav()
        let outcomes = arrows.map { quickNav.pressed($0, modifiers: [], isOn: true) }
            + arrows.map { quickNav.released($0, isOn: true) }
        #expect(outcomes == [.taken, .run(command), .taken, .taken])
    }

    @Test("Left and right together turn it on and off, and the next arrow follows the new state")
    func toggle() {
        var quickNav = ScreenReaderQuickNav()
        #expect(quickNav.pressed(.left, modifiers: [], isOn: false) == .passThrough)
        #expect(quickNav.pressed(.right, modifiers: [], isOn: false) == .toggle)
        #expect(quickNav.released(.left, isOn: true) == .taken)
        #expect(quickNav.released(.right, isOn: true) == .taken)
        #expect(quickNav.pressed(.right, modifiers: [], isOn: true) == .taken)
        #expect(quickNav.pressed(.left, modifiers: [], isOn: true) == .toggle)
        #expect(quickNav.released(.right, isOn: false) == .passThrough)
        #expect(quickNav.released(.left, isOn: false) == .passThrough)
        #expect(quickNav.pressed(.right, modifiers: [], isOn: false) == .passThrough)
    }

    @Test("Option and an arrow scroll a page only while it is on", arguments: [
        (ScreenReaderArrow.up, ScreenReaderCommand.scrollUp), (.down, .scrollDown),
        (.left, .scrollLeft), (.right, .scrollRight),
    ])
    func scroll(arrow: ScreenReaderArrow, command: ScreenReaderCommand) {
        var quickNav = ScreenReaderQuickNav()
        #expect(quickNav.pressed(arrow, modifiers: .option, isOn: false) == .passThrough)
        #expect(quickNav.pressed(arrow, modifiers: .option, isOn: true) == .run(command))
        #expect(quickNav.released(arrow, isOn: true) == .taken)
    }

    @Test("Other modifiers and lost releases leave nothing held")
    func passThroughAndReset() {
        var quickNav = ScreenReaderQuickNav()
        #expect(quickNav.pressed(.right, modifiers: .command, isOn: true) == .passThrough)
        #expect(quickNav.released(.right, isOn: true) == .passThrough)
        #expect(quickNav.pressed(.left, modifiers: [], isOn: true) == .taken)
        quickNav.reset()
        #expect(quickNav.pressed(.right, modifiers: [], isOn: true) == .taken)
        #expect(quickNav.released(.right, isOn: true) == .run(.next))
    }
}

@Suite("Screen reader shortcut keys")
struct ScreenReaderShortcutKeysTests {
    @Test("Every shortcut is found by its own keys", arguments: ScreenReaderShortcut.allCases)
    func foundByKeys(shortcut: ScreenReaderShortcut) {
        #expect(ScreenReaderShortcut(character: shortcut.keys.key.character, modifiers: shortcut.keys.modifiers) == shortcut)
    }

    @Test("A key with other modifiers is not a shortcut")
    func otherModifiers() {
        #expect(ScreenReaderShortcut(character: KeyEquivalent.rightArrow.character, modifiers: .option) == nil)
    }
}
