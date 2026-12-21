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
