import Foundation
import Testing
import TrailClient
import TrailMedia
@testable import TrailMirror

@Suite("Mirror remote touches")
struct MirrorRemoteTouchesTests {
    private static func gesture(
        _ id: String,
        _ kind: ScreenTouch.Kind,
        points: [ScreenTouch.Point],
        duration: UInt64
    ) -> ScreenTouch {
        ScreenTouch(touchID: id, kind: kind, driver: .agent, points: points, durationMilliseconds: duration)
    }

    private static func pointer(_ id: String, _ phase: ScreenPointerPhase, x: Double, y: Double) throws -> ScreenTouch {
        try frame(id, [(0, phase, x, y)])
    }

    /// One pointer frame: each finger as (id, phase, x, y).
    private static func frame(_ id: String, _ fingers: [(UInt8, ScreenPointerPhase, Double, Double)]) throws -> ScreenTouch {
        ScreenTouch(
            touchID: id,
            kind: .pointer,
            driver: .human,
            points: [],
            durationMilliseconds: nil,
            contacts: try fingers.map {
                try ScreenPointerContact(id: $0.0, phase: $0.1, point: NormalizedPoint(x: $0.2, y: $0.3))
            }
        )
    }

    @Test("A swipe plays over its length from when it arrived, then fades and goes")
    func swipePlaysThenGoes() throws {
        var set = MirrorRemoteTouchSet()
        set.receive(Self.gesture("s", .swipe, points: [
            .init(x: 0.5, y: 0.9, milliseconds: 0), .init(x: 0.5, y: 0.1, milliseconds: 400),
        ], duration: 400), at: 100)

        let midway = try #require(set.moments(at: 100.2).first)
        #expect(midway.trail.liftTime == nil)
        #expect(abs((midway.trail.samples.last?.point.y ?? 0) - 0.5) < 1e-9)
        #expect(midway.drawsRing)

        let lifted = try #require(set.moments(at: 100.5).first)
        #expect(lifted.trail.liftTime == 0.4)

        let expiry = try #require(set.nextExpiry)
        #expect(abs(expiry - (100.4 + TouchTrail.tailSeconds)) < 1e-9)
        #expect(set.moments(at: expiry + 0.01).isEmpty)
        set.prune(at: expiry)
        #expect(set.isEmpty)
    }

    @Test("A double tap ripples twice")
    func doubleTapRipplesTwice() {
        var set = MirrorRemoteTouchSet()
        set.receive(Self.gesture("d", .doubleTap, points: [.init(x: 0.5, y: 0.5, milliseconds: 0)], duration: 0), at: 10)
        #expect(set.count == 2)
        #expect(set.moments(at: 10.05).count == 1)
        #expect(set.moments(at: 10 + MirrorRemoteTouchSet.doubleTapGapSeconds + 0.05).count == 2)
    }

    @Test("Another mirror's pointer follows its phases, and a missed began still draws")
    func pointerFollowsPhases() throws {
        var set = MirrorRemoteTouchSet()
        set.receive(try Self.pointer("g", .began, x: 0.2, y: 0.2), at: 1)
        set.receive(try Self.pointer("g", .moved, x: 0.6, y: 0.2), at: 1.1)
        let moving = try #require(set.moments(at: 1.1).first)
        #expect(moving.trail.samples.last?.point == CGPoint(x: 0.6, y: 0.2))
        #expect(moving.trail.liftTime == nil)
        set.receive(try Self.pointer("g", .ended, x: 0.6, y: 0.2), at: 1.2)
        #expect(set.count == 1)
        #expect(set.moments(at: 1.2).first?.trail.liftTime == 1.2)
        set.prune(at: 1.2 + TouchTrail.tailSeconds)
        #expect(set.isEmpty)

        set.receive(try Self.pointer("h", .moved, x: 0.3, y: 0.3), at: 5)
        #expect(set.moments(at: 5).count == 1)
        // A pointer whose mirror went away mid-gesture does not stay forever.
        set.prune(at: 5 + MirrorRemoteTouchSet.abandonedPointerSeconds)
        #expect(set.isEmpty)
    }

    @Test("Two fingers draw two trails; one lifting leaves the other drawing, then it lifts too")
    func twoFingersOneLifts() throws {
        var set = MirrorRemoteTouchSet()
        set.receive(try Self.frame("g", [(0, .began, 0.2, 0.5), (1, .began, 0.8, 0.5)]), at: 1)
        #expect(set.count == 2)
        #expect(set.moments(at: 1).count == 2)

        // Finger 0 lifts where it stood; finger 1 keeps moving.
        set.receive(try Self.frame("g", [(0, .ended, 0.2, 0.5), (1, .moved, 0.8, 0.7)]), at: 1.1)
        let afterLift = set.moments(at: 1.1)
        #expect(afterLift.count == 2)
        #expect(afterLift.filter { $0.trail.liftTime != nil }.count == 1)
        let held = try #require(afterLift.first { $0.trail.liftTime == nil })
        #expect(held.trail.samples.last?.point == CGPoint(x: 0.8, y: 0.7))

        // The lifted finger left the frame; the other keeps going and has not lifted.
        set.receive(try Self.frame("g", [(1, .moved, 0.8, 0.9)]), at: 1.2)
        #expect(set.moments(at: 1.2).filter { $0.trail.liftTime == nil }.count == 1)
        #expect(set.moments(at: 1.2).first { $0.trail.liftTime == nil }?.trail.samples.last?.point == CGPoint(x: 0.8, y: 0.9))

        set.receive(try Self.frame("g", [(1, .ended, 0.8, 0.9)]), at: 1.3)
        #expect(set.moments(at: 1.3).allSatisfy { $0.trail.liftTime != nil })
        set.prune(at: 1.3 + TouchTrail.tailSeconds)
        #expect(set.isEmpty)
    }

    @Test("Past the cap the oldest action goes, never a pointer still down")
    func capDropsTheOldest() throws {
        var set = MirrorRemoteTouchSet()
        set.receive(try Self.pointer("held", .began, x: 0.1, y: 0.1), at: 1)
        for index in 0 ..< MirrorRemoteTouchSet.maximumCount + 2 {
            set.receive(Self.gesture("t\(index)", .tap, points: [.init(x: 0.5, y: 0.5, milliseconds: 0)], duration: 0), at: 1)
        }
        #expect(set.count == MirrorRemoteTouchSet.maximumCount)
        set.receive(try Self.pointer("held", .moved, x: 0.4, y: 0.1), at: 1.1)
        // The held pointer kept its trail: its first point is still where it went down.
        let held = set.moments(at: 1.1).first { $0.trail.liftTime == nil && $0.trail.samples.count > 1 }
        #expect(held?.trail.samples.first?.point == CGPoint(x: 0.1, y: 0.1))
    }

    private static let claude = TrailClientAuthor(kind: .cli, instanceID: "claude-1", name: "Claude Code")

    private static func authoredTap(_ id: String, _ kind: ScreenTouch.Kind = .tap) -> ScreenTouch {
        ScreenTouch(
            touchID: id,
            kind: kind,
            driver: .agent,
            points: [.init(x: 0.3, y: 0.6, milliseconds: 0)],
            durationMilliseconds: 0,
            author: claude
        )
    }

    private static let tapLength = TouchTrail.length(of: [.init(point: .zero, seconds: 0)], duration: 0)

    private static func authored(
        _ id: String,
        _ kind: ScreenTouch.Kind,
        points: [ScreenTouch.Point],
        duration: UInt64 = 0,
        author: TrailClientAuthor = claude
    ) -> ScreenTouch {
        ScreenTouch(
            touchID: id,
            kind: kind,
            driver: .agent,
            points: points,
            durationMilliseconds: duration,
            author: author
        )
    }

    @Test("A touch with an author has its cursor at the finger until it fades; one per double tap")
    func authoredTouchHasCursor() throws {
        var set = MirrorRemoteTouchSet()
        set.receive(Self.authoredTap("t", .doubleTap), at: 10)

        let tags = set.cursors(at: 10.05)
        #expect(tags.count == 1)
        let tag = try #require(tags.first)
        #expect(tag.author == Self.claude)
        #expect(tag.point == CGPoint(x: 0.3, y: 0.6))
        #expect(tag.opacity == 1)
        #expect(set.authoredMoments(at: 10.05).first?.author == Self.claude)
        // The second tap keeps the client's color, with no second name.
        let both = set.authoredMoments(at: 10 + MirrorRemoteTouchSet.doubleTapGapSeconds + 0.05)
        #expect(both.count == 2 && both.allSatisfy { $0.author == Self.claude })
        #expect(set.cursors(at: 10 + MirrorRemoteTouchSet.doubleTapGapSeconds + 0.05).count == 1)

        // The cursor stays its linger after the tap's trail; a client that is not using the
        // device has none after it.
        #expect(!set.cursors(at: 10 + MirrorRemoteTouchSet.tagLingerSeconds - 0.05).isEmpty)
        #expect(set.cursors(at: 10 + Self.tapLength + MirrorRemoteTouchSet.tagLingerSeconds + 0.01).isEmpty)
        set.prune(at: 20)
        #expect(set.isEmpty)
        #expect(!set.hasStandby)
    }

    @Test("A present client's cursor stands by, dimmed, where its action ended, until it leaves")
    func cursorStandsByWhilePresent() throws {
        var set = MirrorRemoteTouchSet()
        set.setPresent([Self.claude.instanceID])
        set.receive(
            Self.authored("s", .swipe, points: [
                .init(x: 0.5, y: 0.8, milliseconds: 0),
                .init(x: 0.5, y: 0.4, milliseconds: 300),
            ], duration: 300),
            at: 10
        )
        // Pressed and lit on the finger while the swipe plays.
        let playing = try #require(set.cursors(at: 10.15).first)
        #expect(playing.pressed && playing.opacity == 1)
        #expect(playing.point.y < 0.8 && playing.point.y > 0.4)

        // Standing by at the swipe's end once the touch has faded and gone.
        set.prune(at: 20)
        #expect(set.isEmpty && set.hasStandby)
        let resting = try #require(set.cursors(at: 20).first)
        #expect(resting.point == CGPoint(x: 0.5, y: 0.4))
        #expect(resting.opacity == MirrorRemoteTouchSet.standbyOpacity)
        #expect(!resting.pressed)

        // The client stops using the device: its cursor goes. Back again (or presence that
        // only arrives now), it stands by where it was.
        set.setPresent([])
        #expect(set.cursors(at: 21).isEmpty && !set.hasStandby)
        set.setPresent([Self.claude.instanceID])
        #expect(set.cursors(at: 22).first?.point == CGPoint(x: 0.5, y: 0.4))
    }

    @Test("An action sent while the last one still plays slides from where the cursor is")
    func cursorSlidesFromWhereItIs() throws {
        var set = MirrorRemoteTouchSet()
        set.setPresent([Self.claude.instanceID])
        set.receive(
            Self.authored("long", .swipe, points: [
                .init(x: 0.2, y: 0.5, milliseconds: 0),
                .init(x: 0.8, y: 0.5, milliseconds: 1000),
            ], duration: 1000),
            at: 10
        )
        let before = try #require(set.cursors(at: 10.3).first).point
        set.receive(Self.authored("tap", .tap, points: [.init(x: 0.5, y: 0.1, milliseconds: 0)]), at: 10.3)
        let after = try #require(set.cursors(at: 10.3).first).point
        #expect(abs(after.x - before.x) < 0.001 && abs(after.y - before.y) < 0.001)
    }

    @Test("A tap plays at once while the cursor slides to it; a swipe waits for the cursor")
    func cursorSlidesToTheNextAction() throws {
        let slide = MirrorRemoteTouchSet.slideSeconds
        var set = MirrorRemoteTouchSet()
        set.setPresent([Self.claude.instanceID])
        set.receive(Self.authored("first", .tap, points: [.init(x: 0.2, y: 0.2, milliseconds: 0)]), at: 10)
        // The first action has nowhere to slide from.
        #expect(set.cursors(at: 10).first?.point == CGPoint(x: 0.2, y: 0.2))
        set.prune(at: 20)

        // A tap: its ripple shows at once, the cursor is on its way and arrives a slide later.
        set.receive(Self.authored("tap", .tap, points: [.init(x: 0.8, y: 0.2, milliseconds: 0)]), at: 20)
        #expect(set.moments(at: 20.01).count == 1)
        let halfway = try #require(set.cursors(at: 20 + slide / 2).first)
        #expect(abs(halfway.point.x - 0.5) < 0.001 && halfway.point.y == 0.2)
        #expect(!halfway.pressed)
        #expect(halfway.opacity > MirrorRemoteTouchSet.standbyOpacity && halfway.opacity < 1)
        #expect(set.cursors(at: 20 + slide + 0.01).first?.point == CGPoint(x: 0.8, y: 0.2))
        #expect(set.cursors(at: 20 + slide + 0.01).count == 1)
        set.prune(at: 30)

        // A swipe: nothing is drawn until the cursor reaches its first point.
        set.receive(
            Self.authored("swipe", .swipe, points: [
                .init(x: 0.8, y: 0.8, milliseconds: 0),
                .init(x: 0.2, y: 0.8, milliseconds: 300),
            ], duration: 300),
            at: 30
        )
        #expect(set.moments(at: 30 + slide / 2).isEmpty)
        let approaching = try #require(set.cursors(at: 30 + slide / 2).first)
        #expect(approaching.point.x == 0.8 && abs(approaching.point.y - 0.5) < 0.001)
        #expect(set.moments(at: 30 + slide + 0.05).count == 1)
        let swiping = try #require(set.cursors(at: 30 + slide + 0.15).first)
        #expect(swiping.pressed && swiping.point.x < 0.8 && swiping.point.x > 0.2)
    }

    @Test("No slide with Reduce Motion, nor to an action that starts where the cursor stands")
    func cursorDoesNotSlide() {
        var set = MirrorRemoteTouchSet()
        set.setPresent([Self.claude.instanceID])
        set.receive(Self.authored("a", .tap, points: [.init(x: 0.2, y: 0.2, milliseconds: 0)]), at: 10)
        set.prune(at: 20)
        set.receive(
            Self.authored("b", .swipe, points: [
                .init(x: 0.2, y: 0.2, milliseconds: 0),
                .init(x: 0.6, y: 0.2, milliseconds: 200),
            ], duration: 200),
            at: 20
        )
        #expect(set.moments(at: 20.01).count == 1)
        set.prune(at: 30)
        set.receive(
            Self.authored("c", .tap, points: [.init(x: 0.9, y: 0.9, milliseconds: 0)]),
            at: 30,
            slides: false
        )
        #expect(set.cursors(at: 30.01).first?.point == CGPoint(x: 0.9, y: 0.9))
    }

    @Test("Each client has its own cursor; a stream that ends keeps them standing by")
    func oneCursorPerClient() {
        let codex = TrailClientAuthor(kind: .mcp, instanceID: "codex-1", name: "Codex")
        var set = MirrorRemoteTouchSet()
        set.setPresent([Self.claude.instanceID, codex.instanceID])
        set.receive(Self.authored("a", .tap, points: [.init(x: 0.2, y: 0.2, milliseconds: 0)]), at: 10)
        set.receive(
            Self.authored("b", .tap, points: [.init(x: 0.7, y: 0.7, milliseconds: 0)], author: codex),
            at: 10.5
        )
        set.prune(at: 20)
        let cursors = set.cursors(at: 20)
        #expect(cursors.map(\.id) == [Self.claude.instanceID, codex.instanceID])
        #expect(cursors.map(\.point) == [CGPoint(x: 0.2, y: 0.2), CGPoint(x: 0.7, y: 0.7)])

        // The stream ends: the touches go, the clients still here keep standing by.
        set.clear()
        #expect(set.isEmpty && set.cursors(at: 21).count == 2)
    }

    @Test("A touch without an author draws with no cursor")
    func anonymousTouchHasNoCursor() {
        var set = MirrorRemoteTouchSet()
        set.receive(Self.gesture("a", .tap, points: [.init(x: 0.5, y: 0.5, milliseconds: 0)], duration: 0), at: 1)
        #expect(set.moments(at: 1.01).count == 1)
        #expect(set.cursors(at: 1.01).isEmpty)
    }

    @Test("Each client keeps the shape and color it got first; the 3D moments carry it")
    @MainActor
    func appearancesAreStable() throws {
        let registry = DriverAppearanceRegistry(palette: [.systemPurple, .systemOrange])
        registry.register("a")
        registry.register("b")
        registry.register("a")
        let a = try #require(registry.appearance(for: "a"))
        let b = try #require(registry.appearance(for: "b"))
        #expect(a.shape == 0 && a.color == .systemPurple)
        #expect(b.shape == 1 && b.color == .systemOrange)
        #expect(registry.appearance(for: "never") == nil)

        let touches = MirrorRemoteTouches(appearances: registry)
        touches.receive(Self.authoredTap("c"))
        let colored = try #require(touches.coloredMoments(at: MirrorTouchClock.now).first)
        let expected = try #require(registry.appearance(for: Self.claude.instanceID))
        #expect(colored.color == expected.color.cgColor)
        touches.clear()
    }

    @Test("The palette leaves out the color nearest the accent")
    @MainActor
    func paletteAvoidsAccent() {
        let palette = DriverAppearanceRegistry.palette(avoiding: .systemPurple)
        #expect(palette.count == 8)
        #expect(!palette.contains(.systemPurple))
    }

    @Test("Each gesture from another client counts, and the count survives a clear")
    @MainActor
    func receivedCountIncrements() {
        let touches = MirrorRemoteTouches(appearances: DriverAppearanceRegistry(palette: [.systemPurple]))
        #expect(touches.receivedCount == 0)
        touches.receive(Self.authoredTap("a"))
        touches.receive(Self.authoredTap("b"))
        #expect(touches.receivedCount == 2)
        touches.clear()
        #expect(touches.receivedCount == 2)
    }

    @Test("A live pointer counts once, when it goes down; a touch without an author never")
    @MainActor
    func receivedCountOncePerGesture() throws {
        let touches = MirrorRemoteTouches(appearances: DriverAppearanceRegistry(palette: [.systemPurple]))
        for phase in [ScreenPointerPhase.began, .moved, .moved, .moved, .ended] {
            touches.receive(ScreenTouch(
                touchID: "p", kind: .pointer, driver: .human,
                points: [], durationMilliseconds: nil,
                contacts: [try ScreenPointerContact(id: 0, phase: phase, point: NormalizedPoint(x: 0.5, y: 0.5))],
                author: Self.claude
            ))
        }
        #expect(touches.receivedCount == 1)
        touches.receive(ScreenTouch(
            touchID: "anon", kind: .tap, driver: .agent,
            points: [.init(x: 0.5, y: 0.5, milliseconds: 0)],
            durationMilliseconds: 0, author: nil
        ))
        #expect(touches.receivedCount == 1)
    }
}
