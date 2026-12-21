import Foundation
import Synchronization
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

/// Every touch reaches a screen reader that explores by touch as a person's finger, whatever client
/// sent it: an element's double tap or long press first touches the element, so the reader's
/// gesture acts on that element and not on whatever had its focus.
@Suite("Screen reader touch", .timeLimit(.minutes(1)))
struct ScreenReaderTouchTests {
    // Regression: with VoiceOver on, `trail double-tap --id <element>` double tapped the element without
    // the reader's focus on it, and the video kept it as one plain `touch`.
    @Test("With the reader on, an element double tap touches the element, waits, then double taps it")
    func doubleTapFocusesFirst() async throws {
        let fixture = try Fixture(reader: ScreenReaderState(enabled: true, reader: .voiceOver))
        defer { fixture.removeFiles() }
        let timeline = try await fixture.withSession { access in
            let video = try await access.startScreenVideo(directory: fixture.directory)
            _ = try await access.performInput(fixture.doubleTap())
            return video.timeline
        }

        #expect(fixture.dispatched() == [
            .element(.tap(applicationID: Fixture.applicationID, target: Fixture.target)),
            .element(.doubleTap(applicationID: Fixture.applicationID, target: Fixture.target)),
        ])
        #expect(try fixture.recordedActions(timeline) == [
            Fixture.Recorded(t: 0, name: "doubleTap", points: []),
            Fixture.Recorded(t: 0, name: "tap", points: [.init(x: 0.5, y: 0.25, ms: 0)]),
            Fixture.Recorded(
                t: ScreenReaderTouch.focusSettleNanoseconds,
                name: "doubleTap",
                points: [.init(x: 0.5, y: 0.25, ms: 0)]
            ),
        ])
        _ = await fixture.runtime.shutdown()
    }

    @Test(
        "With the reader off, absent, or passed by the host's touches, the double tap goes alone",
        arguments: [
            nil,
            ScreenReaderState(enabled: false, reader: .voiceOver),
            ScreenReaderState(enabled: true, reader: .voiceOver, touchReachesReader: false),
        ]
    )
    func doubleTapAlone(reader: ScreenReaderState?) async throws {
        let fixture = try Fixture(reader: reader)
        defer { fixture.removeFiles() }

        _ = try await fixture.withSession { access in try await access.performInput(fixture.doubleTap()) }

        #expect(fixture.dispatched() == [
            .element(.doubleTap(applicationID: Fixture.applicationID, target: Fixture.target)),
        ])
        _ = await fixture.runtime.shutdown()
    }

    @Test(
        "Only a double tap or a long press on an element is preceded by a touch on it",
        arguments: [
            (PlatformElementInputAction.tap(applicationID: "app", target: Fixture.target), false),
            (.doubleTap(applicationID: "app", target: Fixture.target), true),
            (.longPress(applicationID: "app", target: Fixture.target, duration: Fixture.holdDuration), true),
            (.type(applicationID: "app", target: Fixture.target, text: "a"), false),
            (.fill(applicationID: "app", target: Fixture.target, text: "a"), false),
        ]
    )
    func focusRequest(action: PlatformElementInputAction, focuses: Bool) {
        let request = PlatformInputActionRequest(actionID: "action-1", action: .element(action))
        let reader = ScreenReaderState(enabled: true, reader: .talkBack)
        let expected = focuses
            ? PlatformInputActionRequest(
                actionID: "action-1",
                action: .element(.tap(applicationID: "app", target: Fixture.target))
            )
            : nil
        #expect(ScreenReaderTouch.focusRequest(before: request, reader: reader) == expected)
    }

    @Test("A physical touch goes to the reader as it is")
    func physicalTouchAlone() throws {
        let request = PlatformInputActionRequest(
            actionID: "action-1",
            action: .physical(.doubleTap(point: try NormalizedPoint(x: 0.5, y: 0.5)))
        )
        let reader = ScreenReaderState(enabled: true, reader: .voiceOver)
        #expect(ScreenReaderTouch.focusRequest(before: request, reader: reader) == nil)
    }

    // A mouse drag on a mirror takes 200 to 300 ms; VoiceOver reads a swipe only up to about 200 ms and
    // explores past it, so a quick drag on the mirror did not always move to the next element.
    @Test("A one-finger drag that lifts within the window reaches the reader as a person's swipe")
    func quickDragIsASwipe() throws {
        var shaper = ScreenReaderPointerShaper()
        #expect(try shaper.receive(try Self.pointer(1, .began, x: 0.3), at: 0) == [])
        // Frames that come while the reader state is read wait with the first one.
        #expect(try shaper.receive(try Self.pointer(2, .moved, x: 0.5), at: 120_000_000) == [])
        #expect(try shaper.decide(Self.gestureID, readerReaches: true) == [])

        let sent = try shaper.receive(try Self.pointer(9, .ended, x: 0.75), at: 280_000_000)

        // Numbered from one; points to a millionth of the screen, the precision the timeline keeps.
        #expect(Self.described(sent) == [
            "1 began 300000 0",
            "2 moved 390000 20000000",
            "3 moved 480000 40000000",
            "4 moved 570000 60000000",
            "5 moved 660000 80000000",
            "6 ended 750000 100000000",
        ])
        #expect(shaper.deadline(of: Self.gestureID) == nil)
    }

    @Test("A tap reaches the reader with its own length, so two make a double tap")
    func tapKeepsItsLength() throws {
        var shaper = ScreenReaderPointerShaper()
        #expect(try shaper.receive(try Self.pointer(1, .began, x: 0.5), at: 0) == [])
        #expect(try shaper.decide(Self.gestureID, readerReaches: true) == [])

        let sent = try shaper.receive(try Self.pointer(4, .ended, x: 0.5), at: 80_000_000)

        #expect(Self.described(sent) == ["1 began 500000 0", "2 ended 500000 80000000"])
    }

    @Test("A finger still down after the window goes down where it is and explores live, numbered from one")
    func slowDragExplores() throws {
        var shaper = ScreenReaderPointerShaper()
        let window = ScreenReaderTouch.swipeWindowNanoseconds
        #expect(try shaper.receive(try Self.pointer(1, .began, x: 0.3), at: 0) == [])
        #expect(try shaper.decide(Self.gestureID, readerReaches: true) == [])
        #expect(shaper.deadline(of: Self.gestureID) == window)
        #expect(try shaper.receive(try Self.pointer(2, .moved, x: 0.35), at: window / 2) == [])

        var sent = try shaper.receive(try Self.pointer(3, .moved, x: 0.4), at: window)
        sent += try shaper.receive(try Self.pointer(4, .moved, x: 0.45), at: window + 1)
        sent += try shaper.receive(try Self.pointer(5, .ended, x: 0.45), at: window + 2)

        #expect(Self.described(sent) == ["1 began 400000 0", "2 moved 450000 0", "3 ended 450000 0"])
    }

    @Test("A finger held still past the window goes down when the window runs out")
    func heldFingerExpires() throws {
        var shaper = ScreenReaderPointerShaper()
        let window = ScreenReaderTouch.swipeWindowNanoseconds
        #expect(try shaper.receive(try Self.pointer(1, .began, x: 0.3), at: 0) == [])
        #expect(try shaper.decide(Self.gestureID, readerReaches: true) == [])
        #expect(try shaper.expire(Self.gestureID, at: window - 1) == [])

        var sent = try shaper.expire(Self.gestureID, at: window)
        sent += try shaper.receive(try Self.pointer(2, .ended, x: 0.3), at: window * 2)

        #expect(Self.described(sent) == ["1 began 300000 0", "2 ended 300000 0"])
    }

    @Test("With the reader off, the frames that waited for the decision go as they came, then the rest pass")
    func readerOffPasses() throws {
        var shaper = ScreenReaderPointerShaper()
        #expect(try shaper.receive(try Self.pointer(1, .began, x: 0.3), at: 0) == [])
        #expect(try shaper.receive(try Self.pointer(2, .moved, x: 0.4), at: 1) == [])

        var sent = try shaper.decide(Self.gestureID, readerReaches: false)
        sent += try shaper.receive(try Self.pointer(3, .ended, x: 0.7), at: 2)

        #expect(Self.described(sent) == ["1 began 300000 0", "2 moved 400000 0", "3 ended 700000 0"])
    }

    @Test("A gesture that never reaches the device is forgotten, so its next frames pass as they come")
    func forgottenGestureHoldsNothing() throws {
        var shaper = ScreenReaderPointerShaper()
        #expect(try shaper.receive(try Self.pointer(1, .began, x: 0.3), at: 0) == [])
        #expect(try shaper.decide(Self.gestureID, readerReaches: true) == [])

        shaper.forget(Self.gestureID)

        #expect(shaper.deadline(of: Self.gestureID) == nil)
        #expect(try shaper.expire(Self.gestureID, at: ScreenReaderTouch.swipeWindowNanoseconds) == [])
    }

    @Test("A cancelled held gesture sends nothing")
    func heldCancelSendsNothing() throws {
        var shaper = ScreenReaderPointerShaper()
        #expect(try shaper.receive(try Self.pointer(1, .began, x: 0.3), at: 0) == [])
        #expect(try shaper.decide(Self.gestureID, readerReaches: true) == [])
        #expect(try shaper.receive(try Self.pointer(2, .cancelled, x: 0.7), at: 1) == [])
        #expect(shaper.deadline(of: Self.gestureID) == nil)
    }

    @Test(
        "A swipe request that lifts within the window reaches the reader at a person's speed",
        arguments: [
            (300 as UInt64, true, false, 100 as UInt64),
            (400, true, false, 100),
            (600, true, false, 600),
            (300, false, false, 300),
            (300, true, true, 300),
        ]
    )
    func swipeRequest(milliseconds: UInt64, readerOn: Bool, scrollsPast: Bool, expected: UInt64) throws {
        let from = try NormalizedPoint(x: 0.3, y: 0.7)
        let to = try NormalizedPoint(x: 0.7, y: 0.7)
        let request = try InputActionRequest(
            actionID: "8f0c2f9e-6f4a-4a7e-9d1b-3c2a5e7b9a10",
            action: .physical(.swipe(from: from, to: to, duration: InputDuration(milliseconds: milliseconds))),
            scrollsPastScreenReader: scrollsPast
        )
        let reader = ScreenReaderState(enabled: readerOn, reader: .voiceOver)

        let shaped = try ScreenReaderTouch.readerRequest(request, reader: reader)

        #expect(shaped.action == .physical(.swipe(from: from, to: to, duration: try InputDuration(milliseconds: expected))))
    }

    private static let gestureID = "gesture-1"

    private static func described(_ sent: [ScreenReaderPointerShaper.Timed]) -> [String] {
        sent.map {
            "\($0.event.sequence) \($0.event.phase.rawValue) \(Int(($0.event.point.x * 1e6).rounded())) \($0.offsetNanoseconds)"
        }
    }

    private static func pointer(_ sequence: UInt64, _ phase: InteractivePointerPhase, x: Double) throws -> InteractivePointerEvent {
        try InteractivePointerEvent(
            gestureID: gestureID,
            sequence: sequence,
            phase: phase,
            point: NormalizedPoint(x: x, y: 0.7)
        )
    }

    // MARK: - Fixture

    private struct Fixture {
        static let applicationID = "com.example.app"
        static let target = try! ElementTarget(accessibilityIdentifier: "pay")
        static let holdDuration = try! InputDuration(milliseconds: 650)

        struct Recorded: Hashable {
            let t: UInt64
            let name: String
            let points: [ScreenVideoAction.Point]
        }

        /// The settle wait ends at once and moves time to its end.
        let clock = ShortSleepRuntimeClock(start: 0)
        let directory: URL
        let runtime: RuntimeCoordinator
        private let deviceID: DeviceID
        private let calls = DispatchedCalls()

        init(reader: ScreenReaderState?) throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("screen-reader-touch-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "reader-touch-device")
            let geometry = try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
                pixelSize: ScreenPixelSize(width: 200, height: 400),
                scale: 2
            )
            let perception = PlatformPerceptionObservation(
                applicationID: Self.applicationID,
                geometry: geometry,
                nodes: [
                    PlatformPerceptionNode(
                        index: 0,
                        parentIndex: nil,
                        role: .application,
                        platformRole: "Application",
                        frameInScreenPoints: geometry.viewportInScreenPoints,
                        enabled: true
                    ),
                    PlatformPerceptionNode(
                        index: 1,
                        parentIndex: 0,
                        role: .button,
                        platformRole: "Button",
                        accessibilityIdentifier: "pay",
                        frameInScreenPoints: try ScreenRect(x: 10, y: 30, width: 80, height: 40),
                        enabled: true
                    ),
                ]
            )
            let calls = calls
            var input = FakeInputFixture(operation: { action in
                calls.append(action)
                // As a platform does: an element touch reports where it touched.
                let element = try NormalizedPoint(x: 0.5, y: 0.25)
                let touches: [PerformedTouch] = switch action {
                case .element(.tap): [.tap(at: element)]
                case .element(.doubleTap): [.doubleTap(at: element)]
                default: []
                }
                return PlatformActionResult(
                    resolution: InputResolution(method: .explicitPoint, point: element, geometry: geometry),
                    resolutionNanoseconds: 10,
                    dispatchNanoseconds: 20,
                    touches: touches
                )
            })
            input.screenReader = reader
            let adapter = FakeSessionAdapter(
                devices: [try DeviceDescriptor(
                    deviceID: deviceID,
                    platform: .iOS,
                    environment: .simulator,
                    name: "Reader Touch Device",
                    runtime: "Fake",
                    observedState: .started,
                    bootIdentity: "boot-reader-touch",
                    observedMonotonicNanoseconds: 1
                )],
                outputFixture: FakeOutputFixture(
                    screen: geometry,
                    screenshot: try PlatformScreenshot(
                        png: Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82,
                                   0, 0, 0, 200, 0, 0, 1, 144]),
                        geometry: geometry,
                        sha256: String(repeating: "a", count: 64)
                    ),
                    perceptionByApplicationID: [Self.applicationID: perception],
                    screenVideo: FakeScreenVideoDevice(continuable: false)
                ),
                inputFixture: input
            )
            runtime = try RuntimeCoordinator(
                daemonBootID: "daemon-reader-touch",
                adapters: [adapter],
                clock: clock,
                idGenerator: FakeIDGenerator()
            )
        }

        func withSession<Value: Sendable>(
            _ body: @Sendable (DeviceSessionAccess) async throws -> Value
        ) async throws -> Value {
            try await runtime.withSession(deviceID: deviceID, owner: SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "reader-touch",
                operation: "input",
                correlationID: "reader-touch"
            ), operation: body)
        }

        func doubleTap() throws -> InputActionRequest {
            try InputActionRequest(
                actionID: "8f0c2f9e-6f4a-4a7e-9d1b-3c2a5e7b9a10",
                action: .element(.doubleTap(
                    application: ApplicationTarget(identifier: Self.applicationID),
                    query: ElementQuery(accessibilityIdentifier: "pay")
                ))
            )
        }

        func dispatched() -> [PlatformInputAction] {
            calls.all
        }

        func recordedActions(_ timeline: ScreenVideoTimeline) throws -> [Recorded] {
            let decoder = JSONDecoder()
            return try String(contentsOf: timeline.url, encoding: .utf8)
                .split(separator: "\n")
                .map { try decoder.decode(ScreenVideoEvent.self, from: Data($0.utf8)) }
                .compactMap { event in
                    event.action.map { Recorded(t: event.t, name: $0.name, points: $0.points) }
                }
        }

        func removeFiles() {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

/// Every action the fake platform received, in order.
private final class DispatchedCalls: Sendable {
    private let calls = Mutex<[PlatformInputAction]>([])

    var all: [PlatformInputAction] { calls.withLock { $0 } }

    func append(_ action: PlatformInputAction) {
        calls.withLock { $0.append(action) }
    }
}
