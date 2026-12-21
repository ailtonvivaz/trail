import CoreGraphics
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("Per-finger live touch on dtuhidd")
struct IOSSimulatorInteractiveTouchTrackerTests {
    typealias Tracker = IOSSimulatorInteractiveTouchTracker

    /// A tracker whose first finger always starts on an edge: the digitizer path while alone.
    private static func edgeTracker() -> Tracker { Tracker(startsOnEdge: { _ in true }) }

    private static func frame(
        _ sequence: UInt64,
        _ contacts: [(UInt8, InteractivePointerPhase, Double)]
    ) throws -> InteractivePointerEvent {
        try InteractivePointerEvent(
            gestureID: "g",
            sequence: sequence,
            contacts: contacts.map {
                try InteractivePointerContact(id: $0.0, phase: $0.1, point: NormalizedPoint(x: $0.2, y: 0.5))
            }
        )
    }

    private static func contact(_ id: UInt8, _ x: Double, touching: Bool = true) throws -> Tracker.Contact {
        Tracker.Contact(id: id, point: try NormalizedPoint(x: x, y: 0.5), touching: touching)
    }

    @Test("One finger that starts on an edge stays on the digitizer path from down to up")
    func singleFinger() throws {
        var tracker = Self.edgeTracker()
        let down = tracker.advance(try Self.frame(1, [(0, .began, 0.3)]))
        let move = tracker.advance(try Self.frame(2, [(0, .moved, 0.4)]))
        let up = tracker.advance(try Self.frame(3, [(0, .ended, 0.4)]))
        #expect(down == [.single(try NormalizedPoint(x: 0.3, y: 0.5), .down)])
        #expect(move == [.single(try NormalizedPoint(x: 0.4, y: 0.5), .move)])
        #expect(up == [.single(try NormalizedPoint(x: 0.4, y: 0.5), .up)])
        #expect(tracker.active.isEmpty)
        #expect(!tracker.isMultiContact)
    }

    @Test("A finger entering mid-gesture lifts the single finger and puts both down on 0x09")
    func fingerEntersMidGesture() throws {
        var tracker = Self.edgeTracker()
        _ = tracker.advance(try Self.frame(1, [(0, .began, 0.3)]))
        let steps = tracker.advance(try Self.frame(2, [(0, .moved, 0.31), (1, .began, 0.7)]))
        #expect(steps == [
            .single(try NormalizedPoint(x: 0.31, y: 0.5), .up),
            .contacts([try Self.contact(0, 0.31), try Self.contact(1, 0.7)]),
        ])
        #expect(tracker.isMultiContact)
        #expect(tracker.active.map(\.id) == [0, 1])
    }

    @Test("A finger leaving is reported untouched once, the other keeps going on 0x09 down to one finger")
    func fingerLeavesAndOtherContinues() throws {
        var tracker = Self.edgeTracker()
        _ = tracker.advance(try Self.frame(1, [(0, .began, 0.3), (1, .began, 0.7)]))
        let leave = tracker.advance(try Self.frame(2, [(0, .moved, 0.31), (1, .ended, 0.7)]))
        let alone = tracker.advance(try Self.frame(3, [(0, .moved, 0.32)]))
        let end = tracker.advance(try Self.frame(4, [(0, .ended, 0.32)]))
        #expect(leave == [.contacts([try Self.contact(0, 0.31), try Self.contact(1, 0.7, touching: false)])])
        #expect(alone == [.contacts([try Self.contact(0, 0.32)])])
        #expect(end == [.contacts([try Self.contact(0, 0.32, touching: false)])])
        #expect(tracker.active.isEmpty)
    }

    @Test("Releasing a cut gesture lifts what is down on the wire it is on")
    func releaseLiftsActiveFingers() throws {
        var single = Self.edgeTracker()
        _ = single.advance(try Self.frame(1, [(0, .began, 0.3)]))
        #expect(single.release() == [.single(try NormalizedPoint(x: 0.3, y: 0.5), .up)])

        var multi = Self.edgeTracker()
        _ = multi.advance(try Self.frame(1, [(2, .began, 0.3), (5, .began, 0.7)]))
        #expect(multi.release() == [.contacts([
            try Self.contact(2, 0.3, touching: false), try Self.contact(5, 0.7, touching: false),
        ])])
        #expect(Self.edgeTracker().release().isEmpty)
    }

    @Test("A first finger away from every edge is on 0x09 from its first frame and never hands over")
    func awayFromEdgeStartsOnContacts() throws {
        var tracker = Tracker(startsOnEdge: { _ in false })
        let down = tracker.advance(try Self.frame(1, [(0, .began, 0.3)]))
        let pinch = tracker.advance(try Self.frame(2, [(0, .moved, 0.31), (1, .began, 0.7)]))
        #expect(down == [.contacts([try Self.contact(0, 0.3)])])
        #expect(pinch == [.contacts([try Self.contact(0, 0.31), try Self.contact(1, 0.7)])])
        #expect(tracker.isMultiContact)
    }

    // A click on the mirror with VoiceOver on went on 0x09, which VoiceOver ignores for a finger at
    // rest: no tap focused anything and no double tap activated.
    @Test("With VoiceOver on, a first finger away from every edge stays on the digitizer and hands over on a second")
    func voiceOverKeepsSingleFingerOnDigitizer() throws {
        var tracker = Tracker(singleFingerOnDigitizer: true, startsOnEdge: { _ in false })
        let down = tracker.advance(try Self.frame(1, [(0, .began, 0.3)]))
        let up = tracker.advance(try Self.frame(2, [(0, .ended, 0.3)]))
        #expect(down == [.single(try NormalizedPoint(x: 0.3, y: 0.5), .down)])
        #expect(up == [.single(try NormalizedPoint(x: 0.3, y: 0.5), .up)])
        #expect(!tracker.isMultiContact)
    }
}

@Suite("0x09 contact report")
struct IOSSimulatorContactReportTests {
    @Test("Each contact carries its own id and touch flag; a lifted finger is the bare id")
    func perContactState() {
        let bytes = IOSSimulatorTouchscreenWire.contactsReportBytes(
            contacts: [
                .init(id: 1, point: CGPoint(x: 0, y: 1), touching: true),
                .init(id: 4, point: CGPoint(x: 1, y: 0), touching: false),
            ],
            timestamp: 0x0102_0304_0506
        )
        #expect(bytes.count == 58)
        #expect(Array(bytes[0 ... 2]) == [0x09, 2, 0x05])
        #expect(bytes[3] == 0xC1)
        #expect(Array(bytes[4 ... 7]) == [0, 0, 0xFF, 0xFF])
        #expect(bytes[8] == 4)
        #expect(Array(bytes[9 ... 12]) == [0xFF, 0xFF, 0, 0])
        #expect(Array(bytes[40 ... 41]) == [1, 4])
        #expect(Array(bytes[44 ... 49]) == [0x06, 0x05, 0x04, 0x03, 0x02, 0x01])
    }
}
