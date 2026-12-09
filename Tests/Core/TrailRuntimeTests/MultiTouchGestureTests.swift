import Foundation
import Testing
import TrailGestureGeometry
@testable import TrailRuntime

@Suite("Multi-touch gestures")
struct MultiTouchGestureTests {
    private static func point(_ x: Double, _ y: Double) throws -> NormalizedPoint {
        try NormalizedPoint(x: x, y: y)
    }

    private static func duration(_ milliseconds: UInt64) throws -> InputDuration {
        try InputDuration(milliseconds: milliseconds)
    }

    private static func invalidArgument(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            return false
        } catch let error as TrailError {
            return error.code == .invalidArgument
        } catch {
            return false
        }
    }

    // MARK: - Validation

    @Test("Tap, swipe and pinch (with or without rotation) take two to five fingers")
    func sharedFingerCounts() throws {
        let center = try Self.point(0.5, 0.5)
        let end = try Self.point(0.5, 0.2)
        let time = try Self.duration(300)
        for fingers in [0, 1, 6] {
            #expect(Self.invalidArgument { try MultiTouchGesture.tap(point: center, fingers: fingers).validate() })
            #expect(Self.invalidArgument {
                try MultiTouchGesture.swipe(from: center, to: end, fingers: fingers, duration: time).validate()
            })
            #expect(Self.invalidArgument {
                try MultiTouchGesture.pinch(center: center, scale: 2, degrees: 0, fingers: fingers, duration: time).validate()
            })
            #expect(Self.invalidArgument {
                try MultiTouchGesture.pinch(center: center, scale: 1, degrees: 45, fingers: fingers, duration: time).validate()
            })
        }
        for fingers in 2 ... 5 {
            try MultiTouchGesture.tap(point: center, fingers: fingers).validate()
            try MultiTouchGesture.swipe(from: center, to: end, fingers: fingers, duration: time).validate()
            try MultiTouchGesture.pinch(center: center, scale: 2, degrees: 0, fingers: fingers, duration: time).validate()
            try MultiTouchGesture.pinch(center: center, scale: 1, degrees: 45, fingers: fingers, duration: time).validate()
        }
    }

    @Test("Paths take one to five fingers")
    func pathFingerCounts() throws {
        let time = try Self.duration(300)
        func points(_ count: Int, y: Double) throws -> [NormalizedPoint] {
            try (0 ..< count).map { try Self.point(0.1 + Double($0) * 0.1, y) }
        }
        for count in 1 ... 5 {
            try MultiTouchGesture.paths(from: points(count, y: 0.3), to: points(count, y: 0.6), duration: time).validate()
        }
        #expect(Self.invalidArgument {
            try MultiTouchGesture.paths(from: [], to: [], duration: time).validate()
        })
        #expect(Self.invalidArgument {
            try MultiTouchGesture.paths(from: points(6, y: 0.3), to: points(6, y: 0.6), duration: time).validate()
        })
    }

    @Test("Paths reject mismatched and duplicate points")
    func pathMismatchAndDuplicates() throws {
        let time = try Self.duration(300)
        let a = try Self.point(0.2, 0.3)
        let b = try Self.point(0.4, 0.3)
        let c = try Self.point(0.2, 0.7)
        let d = try Self.point(0.4, 0.7)
        #expect(Self.invalidArgument {
            try MultiTouchGesture.paths(from: [a, b], to: [c], duration: time).validate()
        })
        #expect(Self.invalidArgument {
            try MultiTouchGesture.paths(from: [a, a], to: [c, d], duration: time).validate()
        })
        #expect(Self.invalidArgument {
            try MultiTouchGesture.paths(from: [a, b], to: [c, c], duration: time).validate()
        })
        try MultiTouchGesture.paths(from: [a, b], to: [c, d], duration: time).validate()
    }

    @Test("Paths that stay still need no minimum duration, moving ones do")
    func pathDuration() throws {
        let a = try Self.point(0.2, 0.3)
        let b = try Self.point(0.4, 0.3)
        let c = try Self.point(0.2, 0.7)
        let short = try Self.duration(49)
        try MultiTouchGesture.paths(from: [a, b], to: [a, b], duration: short).validate()
        #expect(Self.invalidArgument {
            try MultiTouchGesture.paths(from: [a, b], to: [c, b], duration: short).validate()
        })
        try MultiTouchGesture.paths(from: [a, b], to: [c, b], duration: Self.duration(50)).validate()
    }

    @Test("Pinch scale must be finite and within 0.1...10, and a pinch must change something")
    func pinchScale() throws {
        let center = try Self.point(0.5, 0.5)
        let time = try Self.duration(300)
        for scale in [0.09, 10.1, 0, -2, .nan, .infinity] {
            #expect(Self.invalidArgument {
                try MultiTouchGesture.pinch(center: center, scale: scale, degrees: 0, fingers: 2, duration: time).validate()
            })
        }
        for scale in [0.1, 0.5, 1.01, 10] {
            try MultiTouchGesture.pinch(center: center, scale: scale, degrees: 0, fingers: 2, duration: time).validate()
        }
        // Scale 1 and no rotation changes nothing.
        #expect(Self.invalidArgument {
            try MultiTouchGesture.pinch(center: center, scale: 1, degrees: 0, fingers: 2, duration: time).validate()
        })
    }

    @Test("A pinch can spread and rotate at once")
    func pinchAndRotateTogether() throws {
        let center = try Self.point(0.5, 0.5)
        let plan = try MultiTouchGesture.pinch(
            center: center, scale: 2, degrees: 90, fingers: 2, duration: Self.duration(320)
        ).plan(screenAspectRatio: 0.5)
        func radius(_ points: [NormalizedPoint]) -> Double {
            let dx = points[0].x - center.x
            let dy = (points[0].y - center.y) / 0.5
            return (dx * dx + dy * dy).squareRoot()
        }
        let first = try #require(plan.frames.first)
        let last = try #require(plan.frames.last)
        #expect(abs(radius(last) / radius(first) - 2) < 0.01)
        // First finger started at the circle's right-hand point and ended a quarter turn clockwise (below it).
        #expect(first[0].y == center.y)
        #expect(last[0].y > center.y)
        #expect(abs(last[0].x - center.x) < 0.001)
    }

    @Test("Element multi-touch aims the same gestures at an element and validates like the point form")
    func elementMultiTouch() throws {
        let time = try Self.duration(300)
        try ElementMultiTouch.tap(fingers: 2).validate()
        try ElementMultiTouch.pinch(scale: 2, degrees: 0, fingers: 2, duration: time).validate()
        #expect(Self.invalidArgument { try ElementMultiTouch.tap(fingers: 1).validate() })
        #expect(Self.invalidArgument {
            try ElementMultiTouch.pinch(scale: 1, degrees: 0, fingers: 2, duration: time).validate()
        })
        let center = try Self.point(0.3, 0.7)
        #expect(ElementMultiTouch.tap(fingers: 3).gesture(around: center) == .tap(point: center, fingers: 3))
        let action = InputAction.element(.multiTouch(
            application: .foreground, query: try ElementQuery(label: "Map"), gesture: .pinch(scale: 2, degrees: 0, fingers: 2, duration: time)
        ))
        #expect(action.summary.kind == .pinch)
        #expect(action.summary.scope == .element)
        #expect(action.summary.query != nil)
    }

    @Test("Rotation must be a non-zero finite angle within 720 degrees")
    func rotationDegrees() throws {
        let center = try Self.point(0.5, 0.5)
        let time = try Self.duration(300)
        for degrees in [0.0, 720.1, -720.1, .nan, .infinity] {
            #expect(Self.invalidArgument {
                try MultiTouchGesture.pinch(center: center, scale: 1, degrees: degrees, fingers: 2, duration: time).validate()
            })
        }
        for degrees in [1.0, -90, 720, -720] {
            try MultiTouchGesture.pinch(center: center, scale: 1, degrees: degrees, fingers: 2, duration: time).validate()
        }
    }

    @Test("Moving gestures need at least 50 ms")
    func minimumDuration() throws {
        let center = try Self.point(0.5, 0.5)
        let end = try Self.point(0.5, 0.2)
        let short = try Self.duration(49)
        let enough = try Self.duration(50)
        #expect(Self.invalidArgument {
            try MultiTouchGesture.swipe(from: center, to: end, fingers: 2, duration: short).validate()
        })
        #expect(Self.invalidArgument {
            try MultiTouchGesture.pinch(center: center, scale: 2, degrees: 0, fingers: 2, duration: short).validate()
        })
        #expect(Self.invalidArgument {
            try MultiTouchGesture.pinch(center: center, scale: 1, degrees: 30, fingers: 2, duration: short).validate()
        })
        try MultiTouchGesture.swipe(from: center, to: end, fingers: 2, duration: enough).validate()
        try MultiTouchGesture.pinch(center: center, scale: 2, degrees: 0, fingers: 2, duration: enough).validate()
        try MultiTouchGesture.pinch(center: center, scale: 1, degrees: 30, fingers: 2, duration: enough).validate()
    }

    @Test("Swipe needs distinct endpoints")
    func swipeEndpoints() throws {
        let center = try Self.point(0.5, 0.5)
        #expect(Self.invalidArgument {
            try MultiTouchGesture.swipe(from: center, to: center, fingers: 2, duration: Self.duration(300)).validate()
        })
    }

    @Test("Finger count and duration accessors")
    func accessors() throws {
        let center = try Self.point(0.5, 0.5)
        let time = try Self.duration(300)
        #expect(MultiTouchGesture.tap(point: center, fingers: 3).fingerCount == 3)
        #expect(MultiTouchGesture.tap(point: center, fingers: 3).duration == nil)
        #expect(MultiTouchGesture.pinch(center: center, scale: 2, degrees: 0, fingers: 4, duration: time).fingerCount == 4)
        #expect(MultiTouchGesture.pinch(center: center, scale: 2, degrees: 0, fingers: 4, duration: time).duration == time)
        let paths = MultiTouchGesture.paths(from: [center], to: [center], duration: time)
        #expect(paths.fingerCount == 1)
    }

    // MARK: - Plan geometry

    @Test("A tap is two identical frames 60 ms apart, the fingers laid out like a hand")
    func tapPlan() throws {
        let plan = try MultiTouchGesture.tap(point: Self.point(0.5, 0.4), fingers: 3).plan(screenAspectRatio: 0.5)
        #expect(plan.frames.count == 2)
        #expect(plan.frames[0] == plan.frames[1])
        #expect(plan.frameIntervalMilliseconds == 60)
        #expect(plan.durationMilliseconds == 60)
        #expect(plan.fingerCount == 3)
        // `FingertipLayout`: 0.1 screen widths apart, the middle finger higher; y offsets are in widths, so
        // they shrink by the aspect (0.5) in screen heights.
        let expected = FingertipLayout.offsets(fingers: 3).map { (x: 0.5 + $0.dx, y: 0.4 + $0.dy * 0.5) }
        #expect(zip(plan.frames[0], expected).allSatisfy { abs($0.x - $1.x) < 1e-9 && abs($0.y - $1.y) < 1e-9 })
        #expect(plan.frames[0][1].y < plan.frames[0][0].y)
    }

    @Test("A swipe moves the whole row of fingers from start to end")
    func swipePlan() throws {
        let plan = try MultiTouchGesture
            .swipe(from: Self.point(0.5, 0.8), to: Self.point(0.5, 0.2), fingers: 2, duration: Self.duration(320))
            .plan(screenAspectRatio: 0.5)
        #expect(plan.frames.count == 21)
        #expect(plan.frameIntervalMilliseconds == 16)
        let first = try #require(plan.frames.first)
        let last = try #require(plan.frames.last)
        // Two fingers side by side, finger 0 on the right (`FingertipLayout`).
        #expect(abs(first[0].x - 0.55) < 1e-9 && abs(first[1].x - 0.45) < 1e-9)
        #expect(first.allSatisfy { abs($0.y - 0.8) < 1e-9 })
        #expect(last.allSatisfy { abs($0.y - 0.2) < 1e-9 })
        // Fingers keep their spacing all the way.
        #expect(plan.frames.allSatisfy { abs(($0[0].x - $0[1].x) - 0.1) < 1e-9 })
    }

    @Test("Frame interval and step count come from the duration")
    func timing() throws {
        let center = try Self.point(0.5, 0.5)
        let end = try Self.point(0.5, 0.2)
        // 100 ms: 6 steps (100 / 16), interval 100 / 6 = 16.
        let shortPlan = try MultiTouchGesture.swipe(from: center, to: end, fingers: 2, duration: Self.duration(100))
            .plan(screenAspectRatio: 0.5)
        #expect(shortPlan.frames.count == 7)
        #expect(shortPlan.frameIntervalMilliseconds == 16)
        // 50 ms: 3 steps, interval 16.
        let minimum = try MultiTouchGesture.swipe(from: center, to: end, fingers: 2, duration: Self.duration(50))
            .plan(screenAspectRatio: 0.5)
        #expect(minimum.frames.count == 4)
        #expect(minimum.frameIntervalMilliseconds == 16)
        // 1000 ms: 62 steps, interval 16.
        let long = try MultiTouchGesture.swipe(from: center, to: end, fingers: 2, duration: Self.duration(1000))
            .plan(screenAspectRatio: 0.5)
        #expect(long.frames.count == 63)
        #expect(long.frameIntervalMilliseconds == 16)
    }

    @Test("Spreading grows the radius from 0.1 to 0.1 * scale")
    func pinchSpread() throws {
        let plan = try MultiTouchGesture
            .pinch(center: Self.point(0.5, 0.5), scale: 2, degrees: 0, fingers: 2, duration: Self.duration(320))
            .plan(screenAspectRatio: 1)
        #expect(plan.frames.count == 21)
        let radii = plan.frames.map { abs($0[0].x - $0[1].x) / 2 }
        #expect(abs(radii[0] - 0.1) < 1e-9)
        #expect(abs(radii[radii.count - 1] - 0.2) < 1e-9)
        #expect(zip(radii, radii.dropFirst()).allSatisfy { $0 < $1 })
    }

    @Test("Pinching in shrinks the radius from 0.3 to 0.3 * scale")
    func pinchIn() throws {
        let plan = try MultiTouchGesture
            .pinch(center: Self.point(0.5, 0.5), scale: 0.5, degrees: 0, fingers: 2, duration: Self.duration(320))
            .plan(screenAspectRatio: 1)
        let radii = plan.frames.map { abs($0[0].x - $0[1].x) / 2 }
        #expect(abs(radii[0] - 0.3) < 1e-9)
        #expect(abs(radii[radii.count - 1] - 0.15) < 1e-9)
        #expect(zip(radii, radii.dropFirst()).allSatisfy { $0 > $1 })
    }

    @Test("The narrowest pinch-in still keeps the fingers apart")
    func pinchNarrowest() throws {
        // 0.3 * 0.1 = 0.03, above the 0.02 floor: the scale range itself guards the minimum radius.
        let plan = try MultiTouchGesture
            .pinch(center: Self.point(0.5, 0.5), scale: 0.1, degrees: 0, fingers: 2, duration: Self.duration(300))
            .plan(screenAspectRatio: 1)
        let last = try #require(plan.frames.last)
        #expect(abs(abs(last[0].x - last[1].x) / 2 - 0.03) < 1e-9)
    }

    @Test("A pinch spreads the hand: every finger's offset in points grows by the scale, same direction")
    func pinchKeepsTheHandsShape() throws {
        let aspect = 0.5 // width / height, a phone held upright
        let center = try Self.point(0.5, 0.5)
        let plan = try MultiTouchGesture.pinch(center: center, scale: 2, degrees: 0, fingers: 4, duration: Self.duration(320))
            .plan(screenAspectRatio: aspect)
        let first = try #require(plan.frames.first)
        let last = try #require(plan.frames.last)
        // Points with width = aspect and height = 1.
        func offset(_ p: NormalizedPoint) -> (x: Double, y: Double) { ((p.x - center.x) * aspect, p.y - center.y) }
        for (a, b) in zip(first.map(offset), last.map(offset)) {
            #expect(abs(b.x - 2 * a.x) < 1e-9 && abs(b.y - 2 * a.y) < 1e-9)
        }
    }

    @Test("Rotation keeps each finger's distance and ends turned by the requested angle")
    func rotationGeometry() throws {
        let center = try Self.point(0.5, 0.5)
        let aspect = 0.5
        let plan = try MultiTouchGesture.pinch(center: center, scale: 1, degrees: 90, fingers: 3, duration: Self.duration(160))
            .plan(screenAspectRatio: aspect)
        func offset(_ p: NormalizedPoint) -> (x: Double, y: Double) { ((p.x - center.x) * aspect, p.y - center.y) }
        let first = try #require(plan.frames.first).map(offset)
        for frame in plan.frames {
            for (a, b) in zip(first, frame.map(offset)) {
                #expect(abs(hypot(a.x, a.y) - hypot(b.x, b.y)) < 1e-9)
            }
        }
        // A quarter turn clockwise on screen (y down): (x, y) becomes (-y, x).
        let last = try #require(plan.frames.last).map(offset)
        for (a, b) in zip(first, last) {
            #expect(abs(b.x + a.y) < 1e-9 && abs(b.y - a.x) < 1e-9)
        }
    }

    @Test("A rotation takes at least one step per 5 degrees")
    func rotationSteps() throws {
        let center = try Self.point(0.5, 0.5)
        // 160 ms alone would give 10 steps; 180 degrees needs 36.
        let plan = try MultiTouchGesture.pinch(center: center, scale: 1, degrees: -180, fingers: 2, duration: Self.duration(160))
            .plan(screenAspectRatio: 1)
        #expect(plan.frames.count == 37)
        // Counter-clockwise: finger 0 ends on the left.
        let last = try #require(plan.frames.last?[0])
        #expect(abs(last.x - 0.35) < 1e-9)
        // A slow rotation keeps the step count of its duration instead.
        let slow = try MultiTouchGesture.pinch(center: center, scale: 1, degrees: 10, fingers: 2, duration: Self.duration(320))
            .plan(screenAspectRatio: 1)
        #expect(slow.frames.count == 21)
    }

    @Test("A gesture that would leave the screen throws invalid_argument")
    func leavesScreen() throws {
        let time = try Self.duration(300)
        #expect(Self.invalidArgument {
            _ = try MultiTouchGesture.pinch(center: Self.point(0.95, 0.5), scale: 2, degrees: 0, fingers: 2, duration: time)
                .plan(screenAspectRatio: 1)
        })
        #expect(Self.invalidArgument {
            _ = try MultiTouchGesture.tap(point: Self.point(0.98, 0.5), fingers: 3).plan(screenAspectRatio: 0.5)
        })
        #expect(Self.invalidArgument {
            _ = try MultiTouchGesture.pinch(center: Self.point(0.5, 0.05), scale: 1, degrees: 90, fingers: 2, duration: time)
                .plan(screenAspectRatio: 1)
        })
    }

    @Test("A non-positive aspect ratio is rejected")
    func badAspect() throws {
        let gesture = try MultiTouchGesture.tap(point: Self.point(0.5, 0.5), fingers: 2)
        for aspect in [0.0, -1, .nan, .infinity] {
            #expect(Self.invalidArgument { _ = try gesture.plan(screenAspectRatio: aspect) })
        }
    }

    @Test("Paths interpolate each finger and still paths hold")
    func pathsPlan() throws {
        let a = try Self.point(0.2, 0.2)
        let b = try Self.point(0.8, 0.2)
        let c = try Self.point(0.2, 0.8)
        let d = try Self.point(0.8, 0.8)
        let moving = try MultiTouchGesture.paths(from: [a, b], to: [c, d], duration: Self.duration(320))
            .plan(screenAspectRatio: 0.5)
        #expect(moving.frames.first == [a, b])
        #expect(moving.frames.last == [c, d])
        #expect(moving.frames.count == 21)
        let still = try MultiTouchGesture.paths(from: [a, b], to: [a, b], duration: Self.duration(500))
            .plan(screenAspectRatio: 0.5)
        #expect(still.frames == [[a, b], [a, b]])
        #expect(still.frameIntervalMilliseconds == 500)
        let brief = try MultiTouchGesture.paths(from: [a], to: [a], duration: Self.duration(5))
            .plan(screenAspectRatio: 0.5)
        #expect(brief.frameIntervalMilliseconds == 16)
    }

    // MARK: - Play

    private actor Recorder {
        enum Event: Equatable {
            case sleep(UInt64)
            case send([NormalizedPoint], MultiTouchPhase)
        }

        struct Failure: Error, Equatable {
            let name: String
        }

        private(set) var events: [Event] = []
        private var sendCount = 0
        private let failingSends: [Int: String]

        init(failingSends: [Int: String] = [:]) {
            self.failingSends = failingSends
        }

        func sleep(_ ms: UInt64) {
            events.append(.sleep(ms))
        }

        func send(_ points: [NormalizedPoint], _ phase: MultiTouchPhase) throws {
            let index = sendCount
            sendCount += 1
            if let name = failingSends[index] { throw Failure(name: name) }
            events.append(.send(points, phase))
        }
    }

    private static func fourFramePlan() throws -> MultiTouchPlan {
        let frames = try (0 ..< 4).map { step in
            [try point(0.2 + Double(step) * 0.1, 0.5), try point(0.6, 0.5)]
        }
        return MultiTouchPlan(frames: frames, frameIntervalMilliseconds: 20)
    }

    @Test("Play sends down, moves, then up with a sleep before each step")
    func playOrder() async throws {
        let plan = try Self.fourFramePlan()
        let recorder = Recorder()
        try await plan.play(
            sleepMilliseconds: { await recorder.sleep($0) },
            send: { try await recorder.send($0, $1) }
        )
        let events = await recorder.events
        let expected: [Recorder.Event] = [
            .send(plan.frames[0], .down),
            .sleep(20), .send(plan.frames[1], .move),
            .sleep(20), .send(plan.frames[2], .move),
            .sleep(20), .send(plan.frames[3], .move),
            .sleep(MultiTouchPlan.liftDelayMilliseconds), .send(plan.frames[3], .up),
        ]
        #expect(events == expected)
    }

    @Test("A failed move still lifts at the last delivered frame and rethrows")
    func playLiftsAfterFailure() async throws {
        let plan = try Self.fourFramePlan()
        // Sends: 0 down, 1 move (frame 1), 2 move (frame 2) fails, 3 is the lift.
        let recorder = Recorder(failingSends: [2: "move"])
        await #expect(throws: Recorder.Failure(name: "move")) {
            try await plan.play(
                sleepMilliseconds: { await recorder.sleep($0) },
                send: { try await recorder.send($0, $1) }
            )
        }
        let sent = await recorder.events.compactMap { event -> (phase: MultiTouchPhase, points: [NormalizedPoint])? in
            if case let .send(points, phase) = event { return (phase, points) }
            return nil
        }
        #expect(sent.map(\.phase) == [.down, .move, .up])
        #expect(sent.last?.points == plan.frames[1])
    }

    @Test("A failed first move lifts where the fingers went down")
    func playLiftsAfterFirstMoveFailure() async throws {
        let plan = try Self.fourFramePlan()
        let recorder = Recorder(failingSends: [1: "move"])
        await #expect(throws: Recorder.Failure(name: "move")) {
            try await plan.play(
                sleepMilliseconds: { await recorder.sleep($0) },
                send: { try await recorder.send($0, $1) }
            )
        }
        let events = await recorder.events
        #expect(events.last == .send(plan.frames[0], .up))
    }

    @Test("A failed touch-down still attempts the lift at the first frame")
    func playLiftsAfterDownFailure() async throws {
        let plan = try Self.fourFramePlan()
        let recorder = Recorder(failingSends: [0: "down"])
        await #expect(throws: Recorder.Failure(name: "down")) {
            try await plan.play(
                sleepMilliseconds: { await recorder.sleep($0) },
                send: { try await recorder.send($0, $1) }
            )
        }
        let events = await recorder.events
        #expect(events.last == .send(plan.frames[0], .up))
    }

    @Test("A failed lift still rethrows the original error")
    func playRethrowsOriginalOnFailedLift() async throws {
        let plan = try Self.fourFramePlan()
        let recorder = Recorder(failingSends: [2: "move", 3: "lift"])
        await #expect(throws: Recorder.Failure(name: "move")) {
            try await plan.play(
                sleepMilliseconds: { await recorder.sleep($0) },
                send: { try await recorder.send($0, $1) }
            )
        }
    }

    @Test("A failing sleep (cancellation) also lifts the fingers")
    func playLiftsAfterSleepFailure() async throws {
        let plan = try Self.fourFramePlan()
        let recorder = Recorder()
        await #expect(throws: CancellationError.self) {
            try await plan.play(
                sleepMilliseconds: { _ in throw CancellationError() },
                send: { try await recorder.send($0, $1) }
            )
        }
        let events = await recorder.events
        #expect(events == [.send(plan.frames[0], .down), .send(plan.frames[0], .up)])
    }

    // MARK: - Performed touches

    @Test("A tap reports one tap touch per finger")
    func tapTouches() throws {
        let gesture = try MultiTouchGesture.tap(point: Self.point(0.5, 0.5), fingers: 3)
        let plan = try gesture.plan(screenAspectRatio: 0.5)
        let touches = gesture.performedTouches(plan, startMilliseconds: 7)
        #expect(touches.count == 3)
        #expect(touches.allSatisfy { $0.kind == .tap })
        #expect(touches.allSatisfy { $0.durationMilliseconds == 60 && $0.startMilliseconds == 7 })
        #expect(touches.allSatisfy { $0.points.map(\.ms) == [0, 60] })
        #expect(abs(touches[0].points[0].x - 0.4) < 1e-9)
    }

    @Test("Every other gesture reports swipe touches that follow each finger")
    func movingTouches() throws {
        let gestures: [MultiTouchGesture] = try [
            .swipe(from: Self.point(0.5, 0.8), to: Self.point(0.5, 0.3), fingers: 2, duration: Self.duration(320)),
            .pinch(center: Self.point(0.5, 0.5), scale: 2, degrees: 0, fingers: 2, duration: Self.duration(320)),
            .pinch(center: Self.point(0.5, 0.5), scale: 1, degrees: 45, fingers: 2, duration: Self.duration(320)),
        ]
        for gesture in gestures {
            let plan = try gesture.plan(screenAspectRatio: 0.5)
            let touches = gesture.performedTouches(plan)
            #expect(touches.count == 2)
            #expect(touches.allSatisfy { $0.kind == .swipe })
            #expect(touches.allSatisfy { $0.durationMilliseconds == plan.durationMilliseconds })
            #expect(touches.allSatisfy { $0.points.count == plan.frames.count && $0.startMilliseconds == 0 })
            #expect(touches[1].points.map(\.x) == plan.frames.map { $0[1].x })
        }
    }

    // MARK: - Action summary and request validation

    @Test("Multi-touch actions summarize as tap, swipe, pinch, pinch (with rotation) and multiTouch with a finger count")
    func summaries() throws {
        let center = try Self.point(0.5, 0.5)
        let end = try Self.point(0.5, 0.2)
        let time = try Self.duration(300)
        let gestures: [MultiTouchGesture] = [
            .tap(point: center, fingers: 2),
            .swipe(from: center, to: end, fingers: 3, duration: time),
            .pinch(center: center, scale: 2, degrees: 0, fingers: 4, duration: time),
            .pinch(center: center, scale: 1, degrees: 30, fingers: 5, duration: time),
            .paths(from: [center], to: [end], duration: time),
        ]
        let summaries = gestures.map { InputAction.physical(.multiTouch($0)).summary }
        #expect(summaries.map(\.kind) == [.tap, .swipe, .pinch, .pinch, .multiTouch])
        #expect(summaries.map(\.fingerCount) == [2, 3, 4, 5, 1])
        #expect(summaries.allSatisfy { $0.scope == .physical })
        #expect(summaries[1].endPoint == end)
        #expect(summaries[2].durationMilliseconds == 300)
        // Single-finger actions have no finger count.
        #expect(InputAction.physical(.tap(point: center)).summary.fingerCount == nil)
    }

    @Test("Request validation rejects an invalid multi-touch and accepts a valid one")
    func requestValidation() throws {
        let center = try Self.point(0.5, 0.5)
        let time = try Self.duration(300)
        #expect(Self.invalidArgument {
            _ = try InputActionRequest(
                actionID: "00000000-0000-0000-0000-000000000001",
                action: .physical(.multiTouch(.pinch(center: center, scale: 1, degrees: 0, fingers: 2, duration: time)))
            )
        })
        #expect(Self.invalidArgument {
            _ = try InputActionRequest(
                actionID: "00000000-0000-0000-0000-000000000002",
                action: .physical(.multiTouch(.tap(point: center, fingers: 1)))
            )
        })
        let request = try InputActionRequest(
            actionID: "00000000-0000-0000-0000-000000000003",
            action: .physical(.multiTouch(.pinch(center: center, scale: 1, degrees: 45, fingers: 2, duration: time)))
        )
        #expect(request.action.summary.kind == .pinch)
    }
}
