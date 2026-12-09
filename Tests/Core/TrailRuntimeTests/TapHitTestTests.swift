import Testing
@testable import TrailRuntime

/// The shared hit-test rule before a tap (F5): covered, unrelated answers, moved targets, and the
/// refusal reasons the CLI and MCP both carry.
@Suite("Tap hit-test rule")
struct TapHitTestTests {
    private static func rect(_ x: Double, _ y: Double, _ width: Double, _ height: Double) throws -> ScreenRect {
        try ScreenRect(x: x, y: y, width: width, height: height)
    }

    private static func signature(
        label: String, role: PerceptionRole = .button, frame: ScreenRect
    ) -> ElementSignature {
        ElementSignature(
            role: role, platformRole: role == .button ? "AXButton" : "AXStaticText", label: label,
            frameInScreenPoints: frame
        )
    }

    private static func entry(frame: ScreenRect) throws -> GroundedElement {
        GroundedElement(
            elementID: "entry",
            signature: signature(label: "Multi-touch", frame: frame),
            activationPointInScreenPoints: nil,
            enabled: true, focused: nil, placeholder: nil, descendants: []
        )
    }

    private static let point = try! ScreenPoint(x: 200, y: 172)

    @Test("The element itself at its point is clear")
    func itself() throws {
        let frame = try Self.rect(0, 150, 400, 44)
        let verdict = TapHitTest.judge(
            try Self.entry(frame: frame), occupant: Self.signature(label: "Multi-touch", frame: frame),
            name: "Multi-touch", at: Self.point
        )
        #expect(verdict == .clear)
    }

    @Test("Another element holding the point covers, and says who")
    func covered() throws {
        let verdict = TapHitTest.judge(
            try Self.entry(frame: try Self.rect(0, 150, 400, 44)),
            occupant: Self.signature(label: "Runtime", frame: try Self.rect(0, 140, 400, 80)),
            name: "Runtime", at: Self.point
        )
        #expect(verdict == .covered(cause: "Runtime"))
        let error = TapHitTest.coveredError(cause: "Runtime", elementID: "entry", actionID: "a1")
        #expect(error.code == .targetNotActionable)
        #expect(error.details.contains { $0.key == "reason" && $0.value == "target_covered" })
        #expect(error.details.contains { $0.key == "cause" && $0.value == "Runtime" })
    }

    @Test("A seal elsewhere on screen does not cover a free entry (T1/T2)")
    func freeDespiteSeal() throws {
        let seal = try Self.rect(300, 60, 90, 30)
        let verdict = TapHitTest.judge(
            try Self.entry(frame: try Self.rect(0, 150, 400, 44)),
            occupant: Self.signature(label: "Runtime", role: .text, frame: seal),
            name: "Runtime", at: Self.point
        )
        #expect(verdict == .unrelatedOccupant(frame: seal))
        #expect(TapHitTest.coverage(of: verdict) == .clear)
    }

    @Test("The element drawn somewhere else is moved; its own content is not")
    func moved() throws {
        let old = try Self.rect(0, 150, 400, 44)
        let now = try Self.rect(0, 172, 400, 44)
        let moved = TapHitTest.judge(
            try Self.entry(frame: old), occupant: Self.signature(label: "Multi-touch", frame: now),
            name: "Multi-touch", at: Self.point
        )
        #expect(moved == .moved(current: now))
        let error = TapHitTest.movedError(from: old, to: now, elementID: "entry")
        #expect(error.retryable)
        #expect(error.details.contains { $0.key == "reason" && $0.value == "target_moved" })

        let jitter = TapHitTest.judge(
            try Self.entry(frame: old),
            occupant: Self.signature(label: "Multi-touch", frame: try Self.rect(0, 151, 400, 44)),
            name: "Multi-touch", at: Self.point
        )
        #expect(jitter == .clear)
    }

    @Test("The not-hittable refusal carries its cause")
    func notHittable() {
        let error = TapHitTest.notHittableError(
            cause: "offscreen", message: "off", elementID: "entry", actionID: "a1"
        )
        #expect(error.details.contains { $0.key == "reason" && $0.value == "target_not_hittable" })
        #expect(error.details.contains { $0.key == "cause" && $0.value == "offscreen" })
    }

    @Test("The touch point is the activation point, else the frame's centre; none for an empty frame")
    func touchPoint() throws {
        let grounded = try Self.entry(frame: try Self.rect(0, 150, 400, 44))
        #expect(TapHitTest.touchPoint(of: grounded) == (try ScreenPoint(x: 200, y: 172)))
        let flat = try Self.entry(frame: try Self.rect(10, 10, 0, 0))
        #expect(TapHitTest.touchPoint(of: flat) == nil)
    }
}
