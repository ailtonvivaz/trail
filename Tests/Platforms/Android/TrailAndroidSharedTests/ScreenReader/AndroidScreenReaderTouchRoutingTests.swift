import Testing
import TrailRuntime
@testable import TrailAndroidShared

/// With TalkBack exploring by touch a touch goes to the Emulator as a
/// person's finger; with it off, and for typing and keys, the Runner path stays.
@Suite("Android screen reader touch routing (D10)")
struct AndroidScreenReaderTouchRoutingTests {
    private static let viewport = try! ScreenRect(x: 0, y: 0, width: 400, height: 800)

    @Test("Reader off: every action keeps its usual path")
    func readerOff() async throws {
        for action in try Self.allActions() {
            let plan = try await Self.plan(action, exploresTouch: false)
            #expect(plan == nil, "\(action)")
        }
    }

    @Test("Reader on: physical touches go to the Emulator unchanged, without a focus tap")
    func physicalTouches() async throws {
        let point = try NormalizedPoint(x: 0.25, y: 0.5)
        let duration = try InputDuration(milliseconds: 600)
        let touches: [PhysicalInputAction] = [
            .tap(point: point),
            .doubleTap(point: point),
            .longPress(point: point, duration: duration),
            .swipe(from: point, to: try NormalizedPoint(x: 0.25, y: 0.1), duration: duration),
            .drag(from: point, to: try NormalizedPoint(x: 0.5, y: 0.5), holdDuration: duration, moveDuration: duration),
        ]
        for touch in touches {
            let plan = try #require(try await Self.plan(.physical(touch), exploresTouch: true))
            #expect(plan.request.action == .physical(touch))
            #expect(plan.request.actionID == "action-1")
            #expect(plan.focusFirst == nil)
        }
    }

    @Test("A scroll swipe goes past the reader with two fingers; a plain swipe stays the reader's gesture")
    func scrollPastReader() async throws {
        let swipe = PhysicalInputAction.swipe(
            from: try NormalizedPoint(x: 0.5, y: 0.7),
            to: try NormalizedPoint(x: 0.5, y: 0.3),
            duration: try InputDuration(milliseconds: 300)
        )
        let scroll = try #require(try await AndroidScreenReaderTouchRouting.plan(
            for: PlatformInputActionRequest(actionID: "action-1", action: .physical(swipe), scrollsPastScreenReader: true),
            exploresTouch: { true },
            viewport: { Self.viewport }
        ))
        #expect(scroll.twoFingers)
        #expect(scroll.request.action == .physical(swipe))
        let gesture = try #require(try await Self.plan(.physical(swipe), exploresTouch: true))
        #expect(!gesture.twoFingers)
        let off = try await AndroidScreenReaderTouchRouting.plan(
            for: PlatformInputActionRequest(actionID: "action-1", action: .physical(swipe), scrollsPastScreenReader: true),
            exploresTouch: { false },
            viewport: { Self.viewport }
        )
        #expect(off == nil)
    }

    @Test("Reader on: typing, keys and system actions keep the Runner and never read the state")
    func nonTouches() async throws {
        let target = try ElementTarget(label: "Nome")
        let actions: [PlatformInputAction] = [
            .physical(.typeFocused(text: "abc")),
            .physical(.pressKey(.return)),
            .physical(.home),
            .physical(.back(bestEffort: false)),
            .element(.type(applicationID: "app", target: target, text: "abc")),
            .element(.fill(applicationID: "app", target: target, text: "abc")),
        ]
        for action in actions {
            let reads = ReadCounter()
            let plan = try await AndroidScreenReaderTouchRouting.plan(
                for: PlatformInputActionRequest(actionID: "action-1", action: action),
                exploresTouch: { await reads.read(true) },
                viewport: { Self.viewport }
            )
            #expect(plan == nil, "\(action)")
            #expect(await reads.count == 0, "\(action)")
        }
    }

    @Test("Element tap lands on the activation point; double tap and long press focus it first")
    func elementTouches() async throws {
        let grounding = Self.grounding(
            frame: try ScreenRect(x: 0, y: 100, width: 400, height: 60),
            activation: try ScreenPoint(x: 360, y: 130)
        )
        let expected = try NormalizedPoint(x: 0.9, y: 130.0 / 800)
        let target = try ElementTarget(label: "Salvar")
        let duration = try InputDuration(milliseconds: 800)

        let tap = try #require(try await Self.plan(
            .element(.tap(applicationID: "app", target: target)), exploresTouch: true, grounding: grounding
        ))
        #expect(tap.request.action == .physical(.tap(point: expected)))
        #expect(tap.focusFirst == nil)

        let doubleTap = try #require(try await Self.plan(
            .element(.doubleTap(applicationID: "app", target: target)), exploresTouch: true, grounding: grounding
        ))
        #expect(doubleTap.request.action == .physical(.doubleTap(point: expected)))
        #expect(doubleTap.focusFirst == expected)

        let longPress = try #require(try await Self.plan(
            .element(.longPress(applicationID: "app", target: target, duration: duration)),
            exploresTouch: true,
            grounding: grounding
        ))
        #expect(longPress.request.action == .physical(.longPress(point: expected, duration: duration)))
        #expect(longPress.focusFirst == expected)
    }

    @Test("Without an activation point the frame's centre is used, clamped to the viewport")
    func frameCentreAndClamp() throws {
        let centre = try AndroidScreenReaderTouchRouting.touchPoint(
            of: Self.grounding(frame: try ScreenRect(x: 100, y: 200, width: 200, height: 100), activation: nil),
            in: Self.viewport
        )
        #expect(centre == (try NormalizedPoint(x: 0.5, y: 250.0 / 800)))
        let outside = try AndroidScreenReaderTouchRouting.touchPoint(
            of: Self.grounding(frame: try ScreenRect(x: 0, y: 0, width: 10, height: 10), activation: try ScreenPoint(x: 500, y: 900)),
            in: Self.viewport
        )
        #expect(outside == (try NormalizedPoint(x: 1, y: 1)))
    }

    @Test("An element touch without the resolved element fails typed instead of guessing")
    func missingGrounding() async throws {
        await #expect(throws: TrailError.self) {
            _ = try await Self.plan(.element(.tap(applicationID: "app", target: try ElementTarget(label: "x"))), exploresTouch: true)
        }
    }

    // MARK: - Fixture

    private static func plan(
        _ action: PlatformInputAction,
        exploresTouch: Bool,
        grounding: GroundedElement? = nil
    ) async throws -> AndroidScreenReaderTouchRouting.Plan? {
        try await AndroidScreenReaderTouchRouting.plan(
            for: PlatformInputActionRequest(actionID: "action-1", action: action, grounding: grounding),
            exploresTouch: { exploresTouch },
            viewport: { viewport }
        )
    }

    private static func allActions() throws -> [PlatformInputAction] {
        let point = try NormalizedPoint(x: 0.5, y: 0.5)
        let target = try ElementTarget(label: "Ok")
        return [
            .physical(.tap(point: point)),
            .physical(.doubleTap(point: point)),
            .physical(.longPress(point: point, duration: try InputDuration(milliseconds: 500))),
            .element(.tap(applicationID: "app", target: target)),
            .element(.doubleTap(applicationID: "app", target: target)),
            .element(.type(applicationID: "app", target: target, text: "a")),
        ]
    }

    private static func grounding(frame: ScreenRect, activation: ScreenPoint?) -> GroundedElement {
        GroundedElement(
            elementID: "node-1",
            signature: ElementSignature(role: .button, platformRole: "android.widget.Button", label: "Salvar", frameInScreenPoints: frame),
            activationPointInScreenPoints: activation,
            enabled: true,
            focused: nil,
            placeholder: nil,
            descendants: []
        )
    }
}

private actor ReadCounter {
    private(set) var count = 0

    func read(_ value: Bool) -> Bool {
        count += 1
        return value
    }
}
