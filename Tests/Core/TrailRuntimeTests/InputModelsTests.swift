import Foundation
import Testing
@testable import TrailRuntime

@Suite("R3 Input models")
struct InputModelsTests {
    @Test("Normalized points reject non-finite, unclamped, and out-of-range values")
    func normalizedPointValidation() throws {
        #expect(throws: TrailError.self) { try NormalizedPoint(x: -.leastNonzeroMagnitude, y: 0) }
        #expect(throws: TrailError.self) { try NormalizedPoint(x: 0, y: 1.000_000_1) }
        #expect(throws: TrailError.self) { try NormalizedPoint(x: .nan, y: 0) }
        #expect(throws: TrailError.self) { try NormalizedPoint(x: 0, y: .infinity) }
        #expect(try NormalizedPoint(x: 0, y: 1) == NormalizedPoint(x: 0, y: 1))
    }

    @Test("Element query is exact and requires a semantic selector")
    func elementQueryValidation() throws {
        #expect(throws: TrailError.self) { try ElementQuery(index: 0) }
        #expect(throws: TrailError.self) { try ElementQuery(value: "") }
        #expect(throws: TrailError.self) { try ElementQuery(value: "Continue", index: -1) }
        #expect(throws: TrailError.self) { try ElementQuery(label: "") }
        // Fields combine (1.57): a repeated identifier is narrowed by label, value or role.
        let combined = try ElementQuery(value: "Continue", label: "Continue", accessibilityIdentifier: "continue")
        #expect(combined.value == "Continue")
        #expect(combined.label == "Continue")
        #expect(combined.accessibilityIdentifier == "continue")
        let query = try ElementQuery(
            accessibilityIdentifier: "continue",
            role: .button,
            index: 0
        )
        #expect(query.accessibilityIdentifier == "continue")
        #expect(query.value == nil)
        #expect(query.role == .button)
        #expect(query.index == 0)
    }

    @Test("Every action kind has an explicit scope and redacted summary")
    func allActionSummaries() throws {
        let point = try NormalizedPoint(x: 0.25, y: 0.75)
        let end = try NormalizedPoint(x: 0.75, y: 0.25)
        let query = try ElementQuery(accessibilityIdentifier: "field")
        let application = try ApplicationTarget(identifier: "app.vivaz.sample")
        let short = try InputDuration(milliseconds: 300)
        let long = try InputDuration(milliseconds: 650)
        let actions: [InputAction] = [
            .physical(.tap(point: point)),
            .physical(.doubleTap(point: point)),
            .physical(.longPress(point: point, duration: long)),
            .physical(.swipe(from: point, to: end, duration: short)),
            .physical(.drag(
                from: point,
                to: end,
                holdDuration: short,
                moveDuration: short
            )),
            .physical(.typeFocused(text: "secret text")),
            .physical(.pressKey(.return)),
            .physical(.home),
            .physical(.back(bestEffort: false)),
            .physical(.appSwitcher),
            .physical(.shake),
            .element(.tap(application: application, query: query)),
            .element(.doubleTap(application: application, query: query)),
            .element(.longPress(
                application: application,
                query: query,
                duration: long
            )),
            .element(.type(
                application: application,
                query: query,
                text: "Olá 👋"
            )),
        ]
        let expectedKinds: [InputActionKind] = [
            .tap, .doubleTap, .longPress, .swipe, .drag, .type, .pressKey, .home, .back,
            .appSwitcher, .shake,
            .tap, .doubleTap, .longPress, .type,
        ]
        #expect(actions.map(\.summary.kind) == expectedKinds)
        #expect(actions.prefix(11).allSatisfy { $0.summary.scope == .physical })
        #expect(actions.suffix(4).allSatisfy { $0.summary.scope == .element })
        #expect(actions[5].summary.textUTF8ByteCount == 11)
        #expect(actions[14].summary.textUTF8ByteCount == "Olá 👋".utf8.count)
    }

    @Test("Request validates all text and durations before dispatch")
    func requestValidation() throws {
        let point = try NormalizedPoint(x: 0.1, y: 0.2)
        let same = try NormalizedPoint(x: 0.1, y: 0.2)
        #expect(throws: TrailError.self) {
            try InputActionRequest(
                actionID: Self.actionID(1),
                action: .physical(.swipe(
                    from: point,
                    to: same,
                    duration: try InputDuration(milliseconds: 300)
                ))
            )
        }
        #expect(throws: TrailError.self) {
            try InputActionRequest(
                actionID: Self.actionID(2),
                action: .physical(.longPress(
                    point: point,
                    duration: try InputDuration(milliseconds: 249)
                ))
            )
        }
        #expect(throws: TrailError.self) {
            try InputActionRequest(
                actionID: Self.actionID(3),
                action: .physical(.typeFocused(text: ""))
            )
        }
        #expect(throws: TrailError.self) {
            try InputActionRequest(
                actionID: "NOT-A-UUID",
                action: .physical(.tap(point: point))
            )
        }
    }

    private static func actionID(_ suffix: Int) -> String {
        String(format: "00000000-0000-0000-0000-%012d", suffix)
    }
}

@Suite("InputKeyModifier")
struct InputKeyModifierTests {
    @Test("A key without modifiers is the bare key; modifiers distinguish the action")
    func pressKeyEquality() {
        #expect(PhysicalInputAction.pressKey(.return) == .pressKey(.return, modifiers: []))
        #expect(PhysicalInputAction.pressKey(.return) != .pressKey(.return, modifiers: [.shift]))
        #expect(
            PhysicalInputAction.pressKey(.return, modifiers: [.shift, .command])
                == .pressKey(.return, modifiers: [.command, .shift])
        )
    }

    @Test("The summary keeps a key's modifiers in stable order; a bare key has none")
    func summaryKeepsModifiers() {
        let chord = InputAction.physical(.pressKey(.return, modifiers: [.command, .shift])).summary
        #expect(chord.key == .return)
        #expect(chord.modifiers == [.shift, .command])
        #expect(InputAction.physical(.pressKey(.return)).summary.modifiers == nil)
    }

    @Test("Modifiers come out in stable order with their HID usages")
    func orderAndUsages() {
        #expect(InputKeyModifier.ordered([.command, .control, .shift, .option]) == [.shift, .control, .option, .command])
        #expect(InputKeyModifier.allCases.map(\.hidUsage) == [0xE1, 0xE0, 0xE2, 0xE3])
    }
}
