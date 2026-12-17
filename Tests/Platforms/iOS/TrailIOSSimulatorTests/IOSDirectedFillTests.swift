import Testing
import TrailRuntime
import TrailIOSAccessibility
@testable import TrailIOSSimulator

/// `fill` into a named field: the value is replaced only once the field itself holds focus, and a
/// field that holds it already is not tapped.
@Suite("Directed fill")
struct IOSDirectedFillTests {
    private static let field = IOSSimulatorFieldIdentity(processID: 42, objectID: 1)
    private static let other = IOSSimulatorFieldIdentity(processID: 42, objectID: 2)

    /// What the device saw, with focus and the replacement answered from scripts.
    private final class Device {
        var focus: Result<IOSSimulatorFieldIdentity, IOSFocusMiss>
        var replies: [IOSFocusMiss?]
        var taps = 0
        var writes = 0
        var clock: UInt64 = 0

        init(focus: Result<IOSSimulatorFieldIdentity, IOSFocusMiss>, replies: [IOSFocusMiss?]) {
            self.focus = focus
            self.replies = replies
        }

        func run() async throws {
            _ = try await IOSDirectedFill.perform(
                into: IOSDirectedFillTests.field,
                focused: { self.focus },
                focus: { self.taps += 1; return [] },
                replace: {
                    let reply = self.replies.count > 1 ? self.replies.removeFirst() : self.replies.first ?? nil
                    if reply == nil { self.writes += 1 }
                    return reply
                },
                now: { self.clock },
                sleep: { self.clock += $0 },
                deadlineNanoseconds: 1_000,
                pollNanoseconds: 100
            )
        }
    }

    @Test("A field that already holds focus is replaced without a tap, so no edit menu opens")
    func focusedFieldIsNotTapped() async throws {
        let device = Device(focus: .success(Self.field), replies: [nil])
        try await device.run()
        #expect(device.taps == 0)
        #expect(device.writes == 1)
    }

    @Test("A field without focus is tapped, then replaced once focus arrives")
    func unfocusedFieldIsTapped() async throws {
        let device = Device(focus: .success(Self.other), replies: [.noFocusHolder, .noFocusHolder, nil])
        try await device.run()
        #expect(device.taps == 1)
        #expect(device.writes == 1)
    }

    @Test("When focus never arrives nothing is written and the refusal names the last reason")
    func focusNeverArrives() async throws {
        let device = Device(focus: .failure(.noFocusHolder), replies: [.containersDiffer])
        let error = await #expect(throws: TrailError.self) { try await device.run() }
        #expect(error == IOSFieldEditor.unidentified(.containersDiffer))
        #expect(device.taps == 1)
        #expect(device.writes == 0)
    }
}
