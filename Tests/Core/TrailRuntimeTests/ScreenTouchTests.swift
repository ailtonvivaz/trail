import Foundation
import Synchronization
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Screen touches for the live mirrors")
struct ScreenTouchTests {
    // MARK: Paths

    @Test("Each physical action with a point makes its touch; the rest make none")
    func physicalPaths() throws {
        let a = try NormalizedPoint(x: 0.2, y: 0.8)
        let b = try NormalizedPoint(x: 0.6, y: 0.1)
        let tap = try #require(ScreenTouchGesture.path(for: .tap(point: a)))
        #expect(tap.kind == .tap)
        #expect(tap.points == [.init(x: 0.2, y: 0.8, ms: 0)])
        #expect(tap.durationMilliseconds == 0)

        #expect(ScreenTouchGesture.path(for: .doubleTap(point: a))?.kind == .doubleTap)

        let press = try #require(ScreenTouchGesture.path(for: .longPress(point: a, duration: InputDuration(milliseconds: 600))))
        #expect(press.points == [.init(x: 0.2, y: 0.8, ms: 0), .init(x: 0.2, y: 0.8, ms: 600)])
        #expect(press.durationMilliseconds == 600)

        let swipe = try #require(ScreenTouchGesture.path(for: .swipe(from: a, to: b, duration: InputDuration(milliseconds: 300))))
        #expect(swipe.kind == .swipe)
        #expect(swipe.points == [.init(x: 0.2, y: 0.8, ms: 0), .init(x: 0.6, y: 0.1, ms: 300)])

        let drag = try #require(ScreenTouchGesture.path(for: .drag(
            from: a,
            to: b,
            holdDuration: InputDuration(milliseconds: 200),
            moveDuration: InputDuration(milliseconds: 400)
        )))
        #expect(drag.points == [
            .init(x: 0.2, y: 0.8, ms: 0), .init(x: 0.2, y: 0.8, ms: 200), .init(x: 0.6, y: 0.1, ms: 600),
        ])
        #expect(drag.durationMilliseconds == 600)

        #expect(ScreenTouchGesture.path(for: .pressKey(.return)) == nil)
        #expect(ScreenTouchGesture.path(for: .home) == nil)
        #expect(ScreenTouchGesture.path(for: .typeFocused(text: "a")) == nil)
    }

    // MARK: Hub

    @Test("The hub skips the sender's streams and reaches every other one")
    func hubSkipsTheSender() async throws {
        let hub = ScreenTouchHub(deviceID: "device")
        let senders = hub.subscribe(streamID: "s1", leaseID: "sender")
        let others = hub.subscribe(streamID: "s2", leaseID: "other")
        let event = try Self.tapEvent("t1")
        hub.publish(event, originLeaseID: "sender")
        hub.unsubscribe(streamID: "s1")
        hub.unsubscribe(streamID: "s2")
        #expect(await Self.drain(senders).isEmpty)
        #expect(await Self.drain(others) == [event])
    }

    @Test("A lagging stream keeps only the newest touches and never blocks the publisher")
    func hubDropsTheOldest() async throws {
        let hub = ScreenTouchHub(deviceID: "device")
        let touches = hub.subscribe(streamID: "s1", leaseID: "reader")
        let total = ScreenTouchHub.capacity + 5
        for index in 0 ..< total {
            hub.publish(try Self.tapEvent("t\(index)"), originLeaseID: "agent")
        }
        hub.unsubscribe(streamID: "s1")
        let received = await Self.drain(touches)
        #expect(received.count == ScreenTouchHub.capacity)
        #expect(received.first == (try Self.tapEvent("t5")))
        #expect(received.last == (try Self.tapEvent("t\(total - 1)")))
    }

    // MARK: Session

    @Test("An agent's input reaches another owner's open stream: physical, element and the focus tap of typing")
    func inputReachesTheMirror() async throws {
        let fixture = try Self.makeFixture()
        let mirror = try await fixture.runtime.openSession(deviceID: fixture.device.deviceID, owner: Self.owner("mirror"))
        let agent = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: Self.owner("agent", name: "Claude Code")
        )
        // Every touch names the client whose lease dispatched it.
        let author = ScreenTouchAuthor(kind: .test, instanceID: "touch-agent", name: "Claude Code")
        let stream = try await mirror.access.openScreenStream()
        let own = try await agent.access.openScreenStream()

        let point = try NormalizedPoint(x: 0.25, y: 0.75)
        let end = try NormalizedPoint(x: 0.75, y: 0.25)
        _ = try await agent.access.performInput(InputActionRequest(
            actionID: Self.actionID(1),
            action: .physical(.swipe(from: point, to: end, duration: InputDuration(milliseconds: 300)))
        ))
        _ = try await agent.access.performInput(InputActionRequest(actionID: Self.actionID(2), action: .physical(.pressKey(.return))))
        _ = try await agent.access.performInput(InputActionRequest(
            actionID: Self.actionID(3),
            action: .element(.longPress(
                application: ApplicationTarget(identifier: Self.applicationID),
                query: ElementQuery(accessibilityIdentifier: "field"),
                duration: InputDuration(milliseconds: 650)
            ))
        ))
        // Typing into a field taps it first: that finger shows too.
        _ = try await agent.access.performInput(InputActionRequest(
            actionID: Self.actionID(4),
            action: .element(.type(
                application: ApplicationTarget(identifier: Self.applicationID),
                query: ElementQuery(accessibilityIdentifier: "field"),
                text: "abc"
            ))
        ))

        await stream.close()
        await own.close()
        let received = await Self.drain(stream.touches)
        #expect(received == [
            .gesture(ScreenTouchGesture(
                touchID: Self.actionID(1),
                kind: .swipe,
                driver: .agent,
                points: [.init(x: 0.25, y: 0.75, ms: 0), .init(x: 0.75, y: 0.25, ms: 300)],
                durationMilliseconds: 300,
                author: author
            )),
            .gesture(ScreenTouchGesture(
                touchID: Self.actionID(3),
                kind: .longPress,
                driver: .agent,
                points: [.init(x: 0.5, y: 0.5, ms: 0), .init(x: 0.5, y: 0.5, ms: 650)],
                durationMilliseconds: 650,
                author: author
            )),
            .gesture(ScreenTouchGesture(
                touchID: Self.actionID(4),
                kind: .tap,
                driver: .agent,
                points: [.init(x: 0.5, y: 0.5, ms: 0)],
                durationMilliseconds: 0,
                author: author
            )),
        ])
        #expect(await Self.drain(own.touches).isEmpty)

        await agent.close()
        await mirror.close()
        _ = await fixture.runtime.shutdown()
    }

    @Test("A mirror's live pointer reaches the other mirrors, phase by phase")
    func pointerReachesTheOtherMirrors() async throws {
        let fixture = try Self.makeFixture()
        let sender = try await fixture.runtime.openSession(deviceID: fixture.device.deviceID, owner: Self.owner("sender"))
        let watcher = try await fixture.runtime.openSession(deviceID: fixture.device.deviceID, owner: Self.owner("watcher"))
        let watching = try await watcher.access.openScreenStream()
        let sending = try await sender.access.openScreenStream()

        let point = try NormalizedPoint(x: 0.3, y: 0.3)
        for (sequence, phase) in [InteractivePointerPhase.began, .moved, .ended].enumerated() {
            try await sender.access.performInteractivePointer(InteractivePointerEvent(
                gestureID: "g1",
                sequence: UInt64(sequence + 1),
                phase: phase,
                point: point
            ))
        }

        await watching.close()
        await sending.close()
        let received = await Self.drain(watching.touches)
        #expect(received == [InteractivePointerPhase.began, .moved, .ended].map {
            .pointer(ScreenTouchPointer(
                gestureID: "g1",
                contacts: [try! InteractivePointerContact(id: 0, phase: $0, point: point)],
                driver: .agent,
                author: ScreenTouchAuthor(kind: .test, instanceID: "touch-sender", name: nil)
            ))
        })
        #expect(await Self.drain(sending.touches).isEmpty)

        await sender.close()
        await watcher.close()
        _ = await fixture.runtime.shutdown()
    }

    @Test("A multi-finger pointer reaches the other mirrors as one frame with every finger")
    func multiFingerPointerReachesTheOtherMirrors() async throws {
        let fixture = try Self.makeFixture()
        let sender = try await fixture.runtime.openSession(deviceID: fixture.device.deviceID, owner: Self.owner("sender"))
        let watcher = try await fixture.runtime.openSession(deviceID: fixture.device.deviceID, owner: Self.owner("watcher"))
        let watching = try await watcher.access.openScreenStream()
        let sending = try await sender.access.openScreenStream()

        let left = try NormalizedPoint(x: 0.3, y: 0.3)
        let right = try NormalizedPoint(x: 0.7, y: 0.3)
        let rightMoved = try NormalizedPoint(x: 0.7, y: 0.5)
        // Two fingers down, then the left one lifts while the right one keeps moving.
        let frames: [[InteractivePointerContact]] = [
            [try InteractivePointerContact(id: 0, phase: .began, point: left),
             try InteractivePointerContact(id: 1, phase: .began, point: right)],
            [try InteractivePointerContact(id: 0, phase: .ended, point: left),
             try InteractivePointerContact(id: 1, phase: .moved, point: rightMoved)],
            [try InteractivePointerContact(id: 1, phase: .ended, point: rightMoved)],
        ]
        for (index, contacts) in frames.enumerated() {
            try await sender.access.performInteractivePointer(InteractivePointerEvent(
                gestureID: "g2",
                sequence: UInt64(index + 1),
                contacts: contacts
            ))
        }

        await watching.close()
        await sending.close()
        let received = await Self.drain(watching.touches)
        let author = ScreenTouchAuthor(kind: .test, instanceID: "touch-sender", name: nil)
        #expect(received == frames.map {
            .pointer(ScreenTouchPointer(gestureID: "g2", contacts: $0, driver: .agent, author: author))
        })

        await sender.close()
        await watcher.close()
        _ = await fixture.runtime.shutdown()
    }

    @Test("An interactive pointer carries 1 through 5 fingers")
    func interactivePointerFingerCountIsValidated() throws {
        let point = try NormalizedPoint(x: 0.5, y: 0.5)
        #expect(throws: TrailError.self) {
            try InteractivePointerEvent(gestureID: "g", sequence: 1, phase: .began, points: [])
        }
        #expect(throws: TrailError.self) {
            try InteractivePointerEvent(
                gestureID: "g", sequence: 1, phase: .began, points: Array(repeating: point, count: 6)
            )
        }
        let five = try InteractivePointerEvent(
            gestureID: "g", sequence: 1, phase: .began, points: Array(repeating: point, count: 5)
        )
        #expect(five.fingerCount == 5)
        let single = try InteractivePointerEvent(gestureID: "g", sequence: 1, phase: .began, point: point)
        #expect(single.points == [point])
        #expect(single.point == point)
    }

    // MARK: Support

    private static let applicationID = "app.vivaz.sample"

    private static func tapEvent(_ id: String) throws -> ScreenTouchEvent {
        .gesture(ScreenTouchGesture(touchID: id, kind: .tap, driver: .agent, points: [.init(x: 0.5, y: 0.5, ms: 0)], durationMilliseconds: 0))
    }

    private static func drain(_ touches: AsyncStream<ScreenTouchEvent>) async -> [ScreenTouchEvent] {
        var out: [ScreenTouchEvent] = []
        for await event in touches { out.append(event) }
        return out
    }

    private static func actionID(_ suffix: Int) -> String {
        String(format: "00000000-0000-0000-0000-%012d", suffix)
    }

    private static func owner(_ suffix: String, name: String? = nil) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "touch-\(suffix)",
            operation: "touch.test",
            correlationID: "touch-\(suffix)",
            clientName: name
        )
    }

    private struct Fixture: Sendable {
        let device: DeviceDescriptor
        let runtime: RuntimeCoordinator
    }

    private static func makeFixture() throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "touch-device"),
            platform: .iOS,
            environment: .simulator,
            name: "Touch Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-touch",
            observedMonotonicNanoseconds: 1
        )
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2
        )
        let perception = PlatformPerceptionObservation(
            applicationID: applicationID,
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
                    role: .textField,
                    platformRole: "TextField",
                    accessibilityIdentifier: "field",
                    frameInScreenPoints: try ScreenRect(x: 10, y: 20, width: 80, height: 44),
                    enabled: true
                ),
            ]
        )
        let adapter = FakeSessionAdapter(
            devices: [device],
            outputFixture: FakeOutputFixture(
                screen: geometry,
                screenshot: try PlatformScreenshot(
                    png: Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82,
                               0, 0, 0, 200, 0, 0, 1, 144]),
                    geometry: geometry,
                    sha256: String(repeating: "a", count: 64)
                ),
                perceptionByApplicationID: [applicationID: perception],
                screenStreamSubscription: IdleScreenStreamSubscription()
            ),
            inputFixture: FakeInputFixture(operation: { action in
                // As a platform does: an element action reports the touch it made at the element
                // (typing, the focus tap); a physical one its own touch; keys none.
                let element = try NormalizedPoint(x: 0.5, y: 0.5)
                let touches: [PerformedTouch] = switch action {
                case let .physical(physical): PerformedTouch(physical).map { [$0] } ?? []
                case .element(.tap): [.tap(at: element)]
                case .element(.doubleTap): [.doubleTap(at: element)]
                case let .element(.longPress(_, _, duration)): [.longPress(at: element, milliseconds: duration.milliseconds)]
                case .element(.type), .element(.fill): [.tap(at: element)]
                }
                return PlatformActionResult(
                    resolution: InputResolution(method: .explicitPoint, point: element, geometry: geometry),
                    resolutionNanoseconds: 10,
                    dispatchNanoseconds: 20,
                    touches: touches
                )
            })
        )
        return Fixture(
            device: device,
            runtime: try RuntimeCoordinator(daemonBootID: "daemon-touch", adapters: [adapter], idGenerator: FakeIDGenerator())
        )
    }
}

/// A stream that sends no media and ends when cancelled.
private final class IdleScreenStreamSubscription: PlatformScreenStreamSubscription, Sendable {
    private let state = Mutex<(cancelled: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        await withCheckedContinuation { continuation in
            let done = state.withLock { state -> Bool in
                guard !state.cancelled else { return true }
                state.waiters.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
        return nil
    }

    func requestKeyframe() {}

    func cancel() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.cancelled = true
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}
