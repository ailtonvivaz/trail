import Foundation
import TrailGestureGeometry

/// Several fingers on the screen at once: what a map's pinch, a photo's rotation or a three-finger
/// swipe needs. A single finger stays the plain `PhysicalInputAction` cases (`tap`, `swipe`, …).
///
/// This is the intent an agent, the CLI or the Desktop asks for. Every platform plays the same
/// resolved `MultiTouchPlan` (`plan(screenAspectRatio:)`), so the geometry — where each finger lands,
/// how far apart they are, the arc of a rotation — is decided once, here, and is identical on the
/// iOS Simulator, the Android Emulator and the physical devices.
///
/// Measured in MT0: the iOS Simulator and the iPhone take up
/// to five contacts per digitizer report, the Android emulator up to ten. Five is a hand.
public enum MultiTouchGesture: Sendable, Hashable {
    /// `fingers` fingers side by side, down and up together at `point` (their middle).
    case tap(point: NormalizedPoint, fingers: Int)
    /// `fingers` fingers side by side moving together from `from` to `to` (their middle).
    case swipe(from: NormalizedPoint, to: NormalizedPoint, fingers: Int, duration: InputDuration)
    /// `fingers` fingers evenly on a circle around `center`, its radius multiplied by `scale` (above 1
    /// spreads, zoom in; below 1 pinches, zoom out) while the circle turns by `degrees` (positive is
    /// clockwise on screen, as y grows downward). Both can combine; a rotation is a pinch with scale 1.
    case pinch(center: NormalizedPoint, scale: Double, degrees: Double, fingers: Int, duration: InputDuration)
    /// Each finger from `from[i]` to `to[i]`, together, in a straight line. The general form the
    /// others are shorthand for; `from == to` keeps the fingers still (a hold or a tap).
    case paths(from: [NormalizedPoint], to: [NormalizedPoint], duration: InputDuration)

    public static let maximumFingers = 5
    /// The fewest fingers each shape takes: one is the single-finger action's job, except for the
    /// general `paths`, which accepts it so a caller can compose freely.
    static let minimumSharedFingers = 2

    /// Milliseconds between two reported positions while the fingers move: one display frame, the
    /// pace the MT0 probes used on both platforms.
    public static let frameIntervalMilliseconds: UInt64 = 16
    /// How long a multi-finger tap holds the fingers down.
    public static let tapHoldMilliseconds: UInt64 = 60

    /// Radius of the circle a pinch starts on, in screen widths: small when spreading, wide when
    /// pinching in, so either has room to travel.
    static let pinchSpreadStartRadius = 0.1
    static let pinchInStartRadius = 0.3
    /// Radius of the circle a rotation turns on, in screen widths.
    static let rotationRadius = 0.15
    /// Below this the fingers would land on one another.
    static let minimumRadius = 0.02
    static let scaleRange: ClosedRange<Double> = 0.1 ... 10
    static let degreesRange: ClosedRange<Double> = -720 ... 720

    public var fingerCount: Int {
        switch self {
        case let .tap(_, fingers), let .swipe(_, _, fingers, _), let .pinch(_, _, _, fingers, _):
            fingers
        case let .paths(from, _, _):
            from.count
        }
    }

    public var duration: InputDuration? {
        switch self {
        case .tap: nil
        case let .swipe(_, _, _, duration), let .pinch(_, _, _, _, duration),
             let .paths(_, _, duration):
            duration
        }
    }

    /// Checks what can be checked without the screen: finger counts, scale, angle and timing. Where
    /// the fingers land depends on the screen's shape and is checked by `plan(screenAspectRatio:)`.
    public func validate() throws {
        switch self {
        case let .tap(_, fingers):
            try Self.requireShared(fingers)
        case let .swipe(from, to, fingers, duration):
            try Self.requireShared(fingers)
            guard from != to else {
                throw Self.invalid("A multi-finger swipe needs distinct start and end points.")
            }
            try Self.requireMoving(duration)
        case let .pinch(_, scale, degrees, fingers, duration):
            try Self.requireShared(fingers)
            guard scale.isFinite, Self.scaleRange.contains(scale) else {
                throw Self.invalid("A pinch scale must be in 0.1...10.")
            }
            guard degrees.isFinite, Self.degreesRange.contains(degrees) else {
                throw Self.invalid("A pinch rotation must be in -720...720 degrees.")
            }
            guard scale != 1 || degrees != 0 else {
                throw Self.invalid("A pinch must change the scale (not 1) or turn by a non-zero angle.")
            }
            try Self.requireMoving(duration)
        case let .paths(from, to, duration):
            guard (1 ... Self.maximumFingers).contains(from.count) else {
                throw Self.invalid("A multi-finger gesture takes 1...\(Self.maximumFingers) fingers.")
            }
            guard to.count == from.count else {
                throw Self.invalid("Every finger needs both a start and an end point.")
            }
            guard Set(from).count == from.count, Set(to).count == to.count else {
                throw Self.invalid("Two fingers cannot start or end on the same point.")
            }
            if from != to {
                try Self.requireMoving(duration)
            }
        }
    }

    /// The gesture as frames of finger positions, ready to play.
    ///
    /// `screenAspectRatio` is the screen's width over its height in points, upright, so circles stay
    /// round and spacing stays even on a normalized (`0...1` both ways) screen. Throws
    /// `invalid_argument` when a finger would leave the screen: the caller moves the center or
    /// lowers the scale, Trail never clips a gesture into a different one.
    public func plan(screenAspectRatio aspect: Double) throws -> MultiTouchPlan {
        try validate()
        guard aspect.isFinite, aspect > 0 else {
            throw Self.invalid("The screen's aspect ratio must be a positive number.")
        }
        let interval = Self.frameIntervalMilliseconds
        switch self {
        case let .tap(point, fingers):
            let points = try Self.sideBySide(fingers, around: point, aspect: aspect)
            return MultiTouchPlan(frames: [points, points], frameIntervalMilliseconds: Self.tapHoldMilliseconds)
        case let .swipe(from, to, fingers, duration):
            let start = try Self.sideBySide(fingers, around: from, aspect: aspect)
            let end = try Self.sideBySide(fingers, around: to, aspect: aspect)
            return try Self.straight(from: start, to: end, duration: duration)
        case let .pinch(center, scale, degrees, fingers, duration):
            let startRadius = if scale == 1 {
                Self.rotationRadius
            } else {
                scale > 1 ? Self.pinchSpreadStartRadius : Self.pinchInStartRadius
            }
            let endRadius = startRadius * scale
            guard endRadius >= Self.minimumRadius else {
                throw Self.invalid("The pinch closes the fingers onto one another; use a scale nearer 1.")
            }
            // Small steps along the arc: a rotation drawn as one chord would read as a pinch.
            let steps = max(Self.steps(for: duration), Int((abs(degrees) / 5).rounded(.up)))
            let turn = degrees * .pi / 180
            let frames = try (0 ... steps).map { step in
                let t = Double(step) / Double(steps)
                return try Self.circle(
                    fingers, around: center, radius: startRadius + (endRadius - startRadius) * t,
                    turn: turn * t, aspect: aspect
                )
            }
            return MultiTouchPlan(frames: frames, frameIntervalMilliseconds: Self.interval(duration, steps))
        case let .paths(from, to, duration):
            if from == to {
                return MultiTouchPlan(
                    frames: [from, to],
                    frameIntervalMilliseconds: max(duration.milliseconds, interval)
                )
            }
            return try Self.straight(from: from, to: to, duration: duration)
        }
    }

    // MARK: - Geometry

    private static func straight(
        from start: [NormalizedPoint],
        to end: [NormalizedPoint],
        duration: InputDuration
    ) throws -> MultiTouchPlan {
        let steps = steps(for: duration)
        let frames = try (0 ... steps).map { step in
            let t = Double(step) / Double(steps)
            return try zip(start, end).map { a, b in
                try NormalizedPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }
        }
        return MultiTouchPlan(frames: frames, frameIntervalMilliseconds: interval(duration, steps))
    }

    /// Fingers as a hand puts them down (`FingertipLayout`), centered on `point`.
    private static func sideBySide(
        _ fingers: Int,
        around point: NormalizedPoint,
        aspect: Double
    ) throws -> [NormalizedPoint] {
        try FingertipLayout.points(fingers: fingers, aroundX: point.x, y: point.y, aspect: aspect).map {
            try onScreen(x: $0.x, y: $0.y)
        }
    }

    /// The hand's fingertips (`FingertipLayout.hand`) at a mean `radius` screen widths from `center`,
    /// turned `turn` radians clockwise: a pinch spreads and closes the hand, a rotation turns it.
    private static func circle(
        _ fingers: Int,
        around center: NormalizedPoint,
        radius: Double,
        turn: Double,
        aspect: Double
    ) throws -> [NormalizedPoint] {
        // A screen width is `aspect` screen heights: scale y so the hand keeps its shape in points.
        try FingertipLayout.hand(fingers: fingers, radius: radius, turn: turn).map {
            try onScreen(x: center.x + $0.dx, y: center.y + $0.dy * aspect)
        }
    }

    private static func onScreen(x: Double, y: Double) throws -> NormalizedPoint {
        guard (0 ... 1).contains(x), (0 ... 1).contains(y) else {
            throw invalid("A finger of this gesture would leave the screen; move it inward or make it smaller.")
        }
        return try NormalizedPoint(x: x, y: y)
    }

    private static func steps(for duration: InputDuration) -> Int {
        max(1, Int(duration.milliseconds / frameIntervalMilliseconds))
    }

    private static func interval(_ duration: InputDuration, _ steps: Int) -> UInt64 {
        max(1, duration.milliseconds / UInt64(steps))
    }

    // MARK: - Validation

    private static func requireShared(_ fingers: Int) throws {
        guard (minimumSharedFingers ... maximumFingers).contains(fingers) else {
            throw invalid(
                "A multi-finger gesture takes \(minimumSharedFingers)...\(maximumFingers) fingers; one finger is the plain action."
            )
        }
    }

    private static func requireMoving(_ duration: InputDuration) throws {
        guard duration.milliseconds >= 50 else {
            throw TrailError(
                code: .invalidArgument,
                message: "Input duration is below the supported minimum.",
                details: [.init(key: "field", value: "duration")]
            )
        }
    }

    private static func invalid(_ message: String) -> TrailError {
        TrailError(code: .invalidArgument, message: message)
    }
}

/// The multi-finger gestures that can aim at an element instead of a point (`ElementInputAction.multiTouch`):
/// the fingers go around the element's center. A swipe has no element target, with one finger or many.
public enum ElementMultiTouch: Sendable, Hashable {
    /// `fingers` fingers side by side tapping the element's center.
    case tap(fingers: Int)
    /// A pinch around the element's center (see `MultiTouchGesture.pinch`).
    case pinch(scale: Double, degrees: Double, fingers: Int, duration: InputDuration)

    /// The point gesture this one becomes once the element's center is known.
    public func gesture(around center: NormalizedPoint) -> MultiTouchGesture {
        switch self {
        case let .tap(fingers):
            .tap(point: center, fingers: fingers)
        case let .pinch(scale, degrees, fingers, duration):
            .pinch(center: center, scale: scale, degrees: degrees, fingers: fingers, duration: duration)
        }
    }

    /// The same checks as the point gesture, which do not depend on where the element is.
    public func validate() throws {
        try gesture(around: NormalizedPoint(x: 0.5, y: 0.5)).validate()
    }
}

/// A multi-finger gesture resolved to positions: `frames[0]` is where the fingers go down,
/// every later frame `frameIntervalMilliseconds` after the one before, and the fingers lift at the
/// last frame. Every frame holds the same fingers, in the same order — finger `i` is the same
/// contact from down to up, which each platform turns into its own contact identity.
public struct MultiTouchPlan: Sendable, Hashable {
    public let frames: [[NormalizedPoint]]
    public let frameIntervalMilliseconds: UInt64

    public init(frames: [[NormalizedPoint]], frameIntervalMilliseconds: UInt64) {
        precondition(frames.count >= 2, "A plan has a down frame and an up frame.")
        precondition(
            frames.allSatisfy { $0.count == frames[0].count && !$0.isEmpty },
            "Every frame holds the same fingers."
        )
        self.frames = frames
        self.frameIntervalMilliseconds = frameIntervalMilliseconds
    }

    public var fingerCount: Int { frames[0].count }

    /// From the fingers going down to lifting.
    public var durationMilliseconds: UInt64 {
        UInt64(frames.count - 1) * frameIntervalMilliseconds
    }

    /// Each finger's path, for the touches a platform reports it made (mirror and video).
    public var paths: [[(point: NormalizedPoint, milliseconds: UInt64)]] {
        (0 ..< fingerCount).map { finger in
            frames.enumerated().map { index, frame in
                (frame[finger], UInt64(index) * frameIntervalMilliseconds)
            }
        }
    }
}

extension MultiTouchGesture {
    /// The touches this gesture made when played as `plan`, one per finger, all going down
    /// together: the mirrors draw every finger and the video keeps them (`PlatformActionResult.touches`).
    public func performedTouches(_ plan: MultiTouchPlan, startMilliseconds: UInt64 = 0) -> [PerformedTouch] {
        let kind: ScreenTouchKind = if case .tap = self { .tap } else { .swipe }
        return plan.paths.map { path in
            PerformedTouch(
                kind: kind,
                points: path.map { PerformedTouch.Point($0.point, ms: $0.milliseconds) },
                durationMilliseconds: plan.durationMilliseconds,
                startMilliseconds: startMilliseconds
            )
        }
    }
}

/// One report of a multi-finger touch: every finger down, moved, or lifted together.
public enum MultiTouchPhase: Sendable, Hashable {
    case down
    case move
    case up
}

extension MultiTouchPlan {
    /// Plays the plan through a platform's `send`: the first frame `down`, every later one `move`
    /// after `frameIntervalMilliseconds`, then `up` where the fingers reached. One loop for every
    /// transport, so a pinch has the same pace on each.
    ///
    /// The fingers are always lifted: when a report fails or the wait is cancelled after they went
    /// down, an `up` at the last delivered frame is attempted before the error is rethrown, so no
    /// contact stays on the device's screen.
    public func play(
        isolation: isolated (any Actor)? = #isolation,
        sleepMilliseconds: (UInt64) async throws -> Void,
        send: ([NormalizedPoint], MultiTouchPhase) async throws -> Void
    ) async throws {
        // The first report is inside the guard too: a platform that throws after some contacts went
        // down (a partial delivery) still gets the lift at the first frame.
        var reached = frames[0]
        do {
            try await send(frames[0], .down)
            for frame in frames.dropFirst() {
                try await sleepMilliseconds(frameIntervalMilliseconds)
                try await send(frame, .move)
                reached = frame
            }
            try await sleepMilliseconds(Self.liftDelayMilliseconds)
            try await send(reached, .up)
        } catch {
            do {
                try await send(reached, .up)
            } catch let liftError {
                RuntimeLog.debug(category: "input", "multitouch_lift_failed \(error: liftError)")
            }
            throw error
        }
    }

    /// The pause between the last position and the lift, so the lift is not read as a fling.
    static let liftDelayMilliseconds: UInt64 = 16
}
