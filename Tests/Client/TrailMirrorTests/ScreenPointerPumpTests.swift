import CoreGraphics
import Testing
import TrailClient
@testable import TrailMirror

@Suite("Live screen pointer pump")
@MainActor
struct ScreenPointerPumpTests {
    @Test("began and terminal are preserved while intermediate moves coalesce")
    func boundedOrdering() async throws {
        let probe = PointerSenderProbe()
        let pump = ScreenPointerPump()

        let began = pump.begin(
            at: CGPoint(x: 0.1, y: 0.2),
            sender: { event in await probe.send(event) },
            onFailure: { error in Issue.record("Unexpected pointer failure: \(error)") }
        )
        #expect(began)
        await probe.waitForEventCount(1)

        pump.move(to: CGPoint(x: 0.2, y: 0.3))
        pump.move(to: CGPoint(x: 0.4, y: 0.5))
        pump.end(at: CGPoint(x: 0.7, y: 0.8))

        await probe.releaseOne()
        await probe.waitForEventCount(2)
        await probe.releaseOne()
        await probe.waitForEventCount(3)
        await probe.releaseOne()
        await pump.cancelAndWait()

        let events = await probe.recordedEvents()
        #expect(events.map(\.phase) == [.began, .moved, .ended])
        #expect(events.map(\.sequence) == [1, 2, 3])
        #expect(events[0].point.x == 0.1)
        #expect(events[0].point.y == 0.2)
        #expect(events[1].point.x == 0.7)
        #expect(events[1].point.y == 0.8)
        #expect(events[2].point.x == 0.7)
        #expect(events[2].point.y == 0.8)
        #expect(!pump.isActive)
    }

    @Test("a multi-finger gesture keeps every finger and coalesces to the latest full set")
    func multiFingerCoalescing() async throws {
        let probe = PointerSenderProbe()
        let pump = ScreenPointerPump()
        let began = pump.begin(
            points: [CGPoint(x: 0.4, y: 0.5), CGPoint(x: 0.6, y: 0.5)],
            sender: { event in await probe.send(event) },
            onFailure: { error in Issue.record("Unexpected pointer failure: \(error)") }
        )
        #expect(began)
        await probe.waitForEventCount(1)

        pump.move(to: [CGPoint(x: 0.3, y: 0.5), CGPoint(x: 0.7, y: 0.5)])
        pump.move(to: [CGPoint(x: 0.2, y: 0.5), CGPoint(x: 0.8, y: 0.5)])
        // A set with another finger count is not the gesture's: ignored.
        pump.move(to: [CGPoint(x: 0.9, y: 0.9)])
        pump.end(at: [CGPoint(x: 0.1, y: 0.5), CGPoint(x: 0.9, y: 0.5)])

        await probe.releaseOne()
        await probe.waitForEventCount(2)
        await probe.releaseOne()
        await probe.waitForEventCount(3)
        await probe.releaseOne()
        await pump.cancelAndWait()

        let events = await probe.recordedEvents()
        #expect(events.map(\.phase) == [.began, .moved, .ended])
        #expect(events.allSatisfy { $0.fingerCount == 2 })
        #expect(events[1].points.map(\.x) == [0.1, 0.9])
        #expect(events[2].points.map(\.x) == [0.1, 0.9])
        #expect(!pump.isActive)
    }

    @Test("more than five fingers are refused at begin")
    func tooManyFingers() {
        let pump = ScreenPointerPump()
        let refused = pump.begin(
            points: Array(repeating: CGPoint(x: 0.5, y: 0.5), count: 6),
            sender: { _ in },
            onFailure: { _ in }
        )
        #expect(!refused)
        #expect(!pump.isActive)
    }

    @Test("a cancelled gesture lifts every finger where it last was, not at the origin")
    func cancelKeepsLastPoints() async {
        let probe = PointerSenderProbe(availablePermits: 2)
        let pump = ScreenPointerPump()
        let points = [CGPoint(x: 0.4, y: 0.5), CGPoint(x: 0.6, y: 0.5)]
        let began = pump.begin(
            points: points,
            sender: { event in await probe.send(event) },
            onFailure: { error in Issue.record("Unexpected pointer failure: \(error)") }
        )
        #expect(began)
        await probe.waitForEventCount(1)
        pump.cancel()
        await pump.cancelAndWait()

        let events = await probe.recordedEvents()
        #expect(events.map(\.phase) == [.began, .cancelled])
        #expect(events[1].points.map(\.x) == [0.4, 0.6])
        #expect(events[1].points.map(\.y) == [0.5, 0.5])
    }

    private static func contact(_ id: UInt8, _ phase: ScreenPointerPhase, _ x: Double, _ y: Double = 0.5) -> ScreenPointerContact {
        // swiftlint:disable:next force_try
        try! ScreenPointerContact(id: id, phase: phase, point: try! NormalizedPoint(x: x, y: y))
    }

    private func startFrame(
        _ pump: ScreenPointerPump,
        _ probe: PointerSenderProbe,
        _ contacts: [ScreenPointerContact]
    ) -> Bool {
        pump.send(
            frame: contacts,
            sender: { event in await probe.send(event) },
            onFailure: { error in Issue.record("Unexpected pointer failure: \(error)") }
        )
    }

    private func more(_ pump: ScreenPointerPump, _ contacts: [ScreenPointerContact]) -> Bool {
        pump.send(
            frame: contacts,
            sender: { _ in Issue.record("sender of a running gesture must not be read") },
            onFailure: { _ in }
        )
    }

    @Test("a finger joins mid-gesture with began and the others keep their ids")
    func fingerJoins() async {
        let probe = PointerSenderProbe(availablePermits: 10)
        let pump = ScreenPointerPump()
        #expect(startFrame(pump, probe, [Self.contact(0, .began, 0.2)]))
        await probe.waitForEventCount(1)
        #expect(more(pump, [Self.contact(0, .moved, 0.25), Self.contact(1, .began, 0.8)]))
        await probe.waitForEventCount(2)
        #expect(more(pump, [Self.contact(0, .ended, 0.25), Self.contact(1, .ended, 0.8)]))
        await pump.cancelAndWait()

        let events = await probe.recordedEvents()
        #expect(events.map(\.sequence) == [1, 2, 3])
        #expect(events[1].contacts.map(\.id) == [0, 1])
        #expect(events[1].contacts.map(\.phase) == [.moved, .began])
        #expect(events[2].isFinal)
        #expect(!pump.isActive)
    }

    @Test("a finger leaves and the other keeps going")
    func fingerLeaves() async {
        let probe = PointerSenderProbe(availablePermits: 10)
        let pump = ScreenPointerPump()
        #expect(startFrame(pump, probe, [Self.contact(0, .began, 0.2), Self.contact(1, .began, 0.8)]))
        await probe.waitForEventCount(1)
        #expect(more(pump, [Self.contact(0, .ended, 0.2), Self.contact(1, .moved, 0.7)]))
        await probe.waitForEventCount(2)
        // Finger 0 is gone: a frame that still lists it is refused.
        #expect(!more(pump, [Self.contact(0, .moved, 0.2), Self.contact(1, .moved, 0.6)]))
        #expect(more(pump, [Self.contact(1, .moved, 0.6)]))
        #expect(more(pump, [Self.contact(1, .ended, 0.6)]))
        await pump.cancelAndWait()

        let events = await probe.recordedEvents()
        #expect(events.map { $0.contacts.map(\.id) } == [[0, 1], [0, 1], [1], [1]])
        #expect(events.last?.isFinal == true)
        #expect(!pump.isActive)
    }

    @Test("all-moved frames over the same fingers coalesce, began and ended frames do not")
    func coalescingOnlyPureMoves() async {
        let probe = PointerSenderProbe()
        let pump = ScreenPointerPump()
        #expect(startFrame(pump, probe, [Self.contact(0, .began, 0.1)]))
        await probe.waitForEventCount(1)

        // Queued behind the in-flight began.
        #expect(more(pump, [Self.contact(0, .moved, 0.2)]))
        #expect(more(pump, [Self.contact(0, .moved, 0.3)]))
        #expect(more(pump, [Self.contact(0, .moved, 0.4), Self.contact(1, .began, 0.9)]))
        #expect(more(pump, [Self.contact(0, .moved, 0.5), Self.contact(1, .moved, 0.8)]))
        #expect(more(pump, [Self.contact(0, .moved, 0.6), Self.contact(1, .moved, 0.7)]))
        #expect(more(pump, [Self.contact(0, .ended, 0.6), Self.contact(1, .ended, 0.7)]))

        for count in 2 ... 4 {
            await probe.releaseOne()
            await probe.waitForEventCount(count)
        }
        await probe.releaseOne()
        await probe.waitForEventCount(5)
        await probe.releaseOne()
        await pump.cancelAndWait()

        let events = await probe.recordedEvents()
        #expect(events.map { $0.contacts.map(\.phase) } == [
            [.began],
            [.moved],
            [.moved, .began],
            [.moved, .moved],
            [.ended, .ended],
        ])
        #expect(events[1].contacts[0].point.x == 0.3)
        #expect(events[3].contacts[0].point.x == 0.6)
    }

    @Test("cancel lifts every finger at its last point")
    func cancelLiftsAllAtLastPoints() async {
        let probe = PointerSenderProbe(availablePermits: 10)
        let pump = ScreenPointerPump()
        #expect(startFrame(pump, probe, [Self.contact(0, .began, 0.2), Self.contact(1, .began, 0.8)]))
        await probe.waitForEventCount(1)
        #expect(more(pump, [Self.contact(0, .moved, 0.3), Self.contact(1, .moved, 0.7)]))
        await probe.waitForEventCount(2)
        await pump.cancelAndWait()

        let events = await probe.recordedEvents()
        #expect(events.count == 3)
        #expect(events[2].contacts.map(\.phase) == [.cancelled, .cancelled])
        #expect(events[2].contacts.map(\.point.x) == [0.3, 0.7])
        #expect(events[2].phase == .cancelled)
        #expect(!pump.isActive)
        // No gesture: cancel is a no-op.
        pump.cancel()
        #expect(!pump.isActive)
    }

    @Test("invalid frames are refused")
    func invalidFramesRefused() async {
        let probe = PointerSenderProbe(availablePermits: 10)
        let pump = ScreenPointerPump()
        // No gesture: anything but began is refused; so are empty, duplicate-id and six-finger frames.
        #expect(!startFrame(pump, probe, [Self.contact(0, .moved, 0.2)]))
        #expect(!startFrame(pump, probe, []))
        #expect(!startFrame(pump, probe, [Self.contact(0, .began, 0.2), Self.contact(0, .began, 0.3)]))
        #expect(!startFrame(pump, probe, (0 ..< 6).map { Self.contact(UInt8($0), .began, 0.1) }))
        #expect(!pump.isActive)

        #expect(startFrame(pump, probe, [Self.contact(0, .began, 0.2), Self.contact(1, .began, 0.8)]))
        // Missing finger 1, began for a finger already down, moved for an unknown finger.
        #expect(!more(pump, [Self.contact(0, .moved, 0.3)]))
        #expect(!more(pump, [Self.contact(0, .began, 0.3), Self.contact(1, .moved, 0.7)]))
        #expect(!more(pump, [Self.contact(0, .moved, 0.3), Self.contact(1, .moved, 0.7), Self.contact(2, .moved, 0.5)]))
        // A sixth finger would exceed five down.
        #expect(more(pump, (2 ..< 5).map { Self.contact(UInt8($0), .began, 0.5) } + [
            Self.contact(0, .moved, 0.3), Self.contact(1, .moved, 0.7),
        ]))
        #expect(!more(pump, [
            Self.contact(0, .moved, 0.3), Self.contact(1, .moved, 0.7), Self.contact(2, .moved, 0.5),
            Self.contact(3, .moved, 0.5), Self.contact(4, .moved, 0.5), Self.contact(5, .began, 0.5),
        ]))
        await pump.cancelAndWait()
        let events = await probe.recordedEvents()
        #expect(events.map(\.sequence) == [1, 2, 3])
        #expect(events.last?.phase == .cancelled)
    }

    @Test("tap is a real down/up lifecycle without a synthesized swipe")
    func tapLifecycle() async {
        let probe = PointerSenderProbe(availablePermits: 2)
        let pump = ScreenPointerPump()
        let point = CGPoint(x: 0.3, y: 0.6)

        let began = pump.begin(
            at: point,
            sender: { event in await probe.send(event) },
            onFailure: { error in Issue.record("Unexpected pointer failure: \(error)") }
        )
        #expect(began)
        pump.end(at: point)
        await pump.cancelAndWait()

        let events = await probe.recordedEvents()
        #expect(events.map(\.phase) == [.began, .ended])
        #expect(events.map(\.sequence) == [1, 2])
    }

    // A double click on the mirror: the second click came while the first tap's last frame was still
    // waiting for the daemon, and was refused, so the device got one tap.
    @Test("a tap that begins while the last one is still on its way waits behind it", .timeLimit(.minutes(1)))
    func secondTapWaits() async {
        let probe = PointerSenderProbe()
        let pump = ScreenPointerPump()
        let first = CGPoint(x: 0.3, y: 0.6)
        let second = CGPoint(x: 0.31, y: 0.61)
        let sender: ScreenPointerPump.Sender = { event in await probe.send(event) }
        let onFailure: ScreenPointerPump.FailureHandler = { error in Issue.record("Unexpected pointer failure: \(error)") }

        #expect(pump.begin(at: first, sender: sender, onFailure: onFailure))
        pump.end(at: first)
        await probe.waitForEventCount(1)
        #expect(pump.begin(at: second, sender: sender, onFailure: onFailure))
        pump.end(at: second)
        for count in 2 ... 4 {
            await probe.releaseOne()
            await probe.waitForEventCount(count)
        }
        await probe.releaseOne()
        await pump.cancelAndWait()

        let events = await probe.recordedEvents()
        #expect(events.map { "\($0.phase) \($0.sequence) \($0.point.x)" } == [
            "began 1 0.3", "ended 2 0.3", "began 1 0.31", "ended 2 0.31",
        ])
        #expect(Set(events.map(\.gestureID)).count == 2)
        #expect(!pump.isActive)
    }
}

private actor PointerSenderProbe {
    private var events: [ScreenPointerEvent] = []
    private var availablePermits: Int
    private var sendWaiters: [CheckedContinuation<Void, Never>] = []
    private var countWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(availablePermits: Int = 0) {
        self.availablePermits = availablePermits
    }

    func send(_ event: ScreenPointerEvent) async {
        events.append(event)
        resumeCountWaiters()
        if availablePermits > 0 {
            availablePermits -= 1
            return
        }
        await withCheckedContinuation { continuation in
            sendWaiters.append(continuation)
        }
    }

    func releaseOne() {
        guard !sendWaiters.isEmpty else {
            availablePermits += 1
            return
        }
        sendWaiters.removeFirst().resume()
    }

    func waitForEventCount(_ count: Int) async {
        guard events.count < count else { return }
        await withCheckedContinuation { continuation in
            countWaiters.append((count, continuation))
        }
    }

    func recordedEvents() -> [ScreenPointerEvent] { events }

    private func resumeCountWaiters() {
        var remaining: [(Int, CheckedContinuation<Void, Never>)] = []
        for waiter in countWaiters {
            if events.count >= waiter.0 {
                waiter.1.resume()
            } else {
                remaining.append(waiter)
            }
        }
        countWaiters = remaining
    }
}
