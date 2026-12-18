import Testing
import TrailRuntime
import TrailIOSAccessibility
@testable import TrailIOSSimulator

/// `type` into a named field: keys go out only once the field itself holds focus.
@Suite("Directed typing")
struct IOSDirectedTypingTests {
    private static let field = IOSSimulatorFieldIdentity(processID: 42, objectID: 1)
    private static let other = IOSSimulatorFieldIdentity(processID: 42, objectID: 2)

    /// What the device saw, in order, with focus answered from a script.
    private final class Device {
        var focusAnswers: [IOSSimulatorFieldIdentity?]
        var taps = 0
        var sent: [PhysicalInputAction] = []
        var failSending = false
        /// Reads after the tap that fail before focus is answered.
        var failReads = 0
        var clock: UInt64 = 0

        init(focus: [IOSSimulatorFieldIdentity?]) { focusAnswers = focus }

        func focused() -> IOSSimulatorFieldIdentity? {
            focusAnswers.count > 1 ? focusAnswers.removeFirst() : focusAnswers.first ?? nil
        }

        func run(_ text: String, replacing: Bool = false) async throws {
            _ = try await IOSDirectedTyping.perform(
                text,
                replacing: replacing,
                into: IOSDirectedTypingTests.field,
                focused: {
                    if self.taps > 0, self.failReads > 0 {
                        self.failReads -= 1
                        throw TrailError(code: .capabilityUnavailable, message: "stale tree")
                    }
                    return self.focused().map { .success($0) } ?? .failure(.noFocusHolder)
                },
                focus: { self.taps += 1; return [] },
                send: { action in
                    if self.failSending { throw TrailError(code: .internal, message: "HID down") }
                    self.sent.append(action)
                },
                now: { self.clock },
                sleep: { self.clock += $0 },
                deadlineNanoseconds: 1_000,
                pollNanoseconds: 100
            )
        }
    }

    /// The whole text, selected and deleted by keys before the new text: what a `fill` sends.
    private static let clearKeys: [PhysicalInputAction] = [
        IOSDirectedTyping.caretToEnd, IOSDirectedTyping.selectToStart, IOSDirectedTyping.deleteSelection,
    ]

    @Test("A fill into a focused field clears it by keys, then types, without a tap (no edit menu)")
    func replacingFocused() async throws {
        let device = Device(focus: [Self.field])
        try await device.run("ab", replacing: true)
        #expect(device.taps == 0)
        #expect(device.sent == Self.clearKeys + [.typeFocused(text: "ab")])
    }

    @Test("A fill into a field without focus taps it, then clears and types once it holds focus")
    func replacingTapped() async throws {
        let device = Device(focus: [Self.other, nil, Self.field])
        try await device.run("ab", replacing: true)
        #expect(device.taps == 1)
        #expect(device.sent == Self.clearKeys + [.typeFocused(text: "ab")])
    }

    @Test("A clear (a fill with no text) only clears")
    func replacingWithNothing() async throws {
        let device = Device(focus: [Self.field])
        try await device.run("", replacing: true)
        #expect(device.sent == Self.clearKeys)
    }

    @Test("A fill sends no key when focus stays on another field")
    func replacingFocusNeverArrives() async throws {
        let device = Device(focus: [Self.other])
        await #expect(throws: TrailError.self) { try await device.run("ab", replacing: true) }
        #expect(device.sent.isEmpty)
    }

    @Test("A fill that fails once the clear went out is an unknown outcome")
    func replacingFailureIsUnknown() async throws {
        let device = Device(focus: [Self.field])
        device.failSending = true
        let error = await #expect(throws: TrailError.self) { try await device.run("ab", replacing: true) }
        #expect(error?.code == .actionOutcomeUnknown)
    }

    @Test("A field that already holds focus is typed into at its caret, without a tap")
    func alreadyFocused() async throws {
        let device = Device(focus: [Self.field])
        try await device.run("ab")
        #expect(device.taps == 0)
        #expect(device.sent == [.typeFocused(text: "ab")])
    }

    @Test("A field without focus is tapped, then typed into at the end once it holds focus")
    func tappedThenAppended() async throws {
        let device = Device(focus: [Self.other, nil, Self.other, Self.field])
        try await device.run("ab")
        #expect(device.taps == 1)
        #expect(device.sent == [IOSDirectedTyping.caretToEnd, .typeFocused(text: "ab")])
    }

    @Test("A read that fails while focus arrives is read again")
    func staleReadWhileFocusing() async throws {
        let device = Device(focus: [nil, Self.field])
        device.failReads = 2
        try await device.run("ab")
        #expect(device.taps == 1)
        #expect(device.sent == [IOSDirectedTyping.caretToEnd, .typeFocused(text: "ab")])
    }

    @Test("No key is sent when focus stays on another field")
    func focusNeverArrives() async throws {
        // Keys sent now would reach the other field.
        let device = Device(focus: [Self.other])
        await #expect(throws: IOSFieldEditor.unidentified(.objectChanged)) { try await device.run("ab") }
        #expect(device.taps == 1)
        #expect(device.sent.isEmpty)
    }

    @Test("The refusal names why focus was never proven")
    func refusalNamesTheMiss() async throws {
        let device = Device(focus: [nil])
        let error = await #expect(throws: TrailError.self) { try await device.run("ab") }
        #expect(error?.details.first { $0.key == "reason" }?.value == "focus_not_acquired")
        #expect(error?.details.first { $0.key == "cause" }?.value == "no_focus_holder")
        #expect(device.sent.isEmpty)
    }

    @Test("A key that fails after focus was proven is an unknown outcome")
    func failedKeys() async throws {
        let device = Device(focus: [Self.field])
        device.failSending = true
        let error = await #expect(throws: TrailError.self) { try await device.run("ab") }
        #expect(error?.code == .actionOutcomeUnknown)
    }
}
