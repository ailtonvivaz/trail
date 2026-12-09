import Foundation

/// Where the hinge goes when the grip is let go: the angle it would reach coasting on at the
/// release speed decides; close to shut it shuts, close to flat it opens flat, between it stays.
/// A flick toward either end so carries the hinge there; a slow release only settles at the ends.
public struct HingeFling: Sendable {
    public struct Limits: Equatable, Sendable {
        /// Below this coasting angle the hinge shuts, above `openAbove` it opens flat.
        public var shutBelow = 30.0
        public var openAbove = 130.0
        /// How long the release speed carries on: a flick's coast, not a throw across the range.
        public var coast = 0.15

        public init() {}
    }

    /// Only the last moments of the drag count toward the release speed.
    public static let window = 0.1

    public var limits = Limits()
    private var samples: [(time: Double, angle: Double)] = []

    public init(limits: Limits = Limits()) {
        self.limits = limits
    }

    public mutating func record(_ angle: Double, at time: Double) {
        samples.append((time, angle))
        samples.removeAll { time - $0.time > Self.window }
    }

    /// Degrees per second over the last moments; 0 without two samples apart in time.
    public func velocity(at time: Double) -> Double {
        let recent = samples.filter { time - $0.time <= Self.window }
        guard let first = recent.first, let last = recent.last, last.time - first.time > 0.005 else { return 0 }
        return (last.angle - first.angle) / (last.time - first.time)
    }

    /// The end the hinge goes to, or nil to stay at `angle`.
    public func settle(from angle: Double, at time: Double) -> Double? {
        let coasting = angle + velocity(at: time) * limits.coast
        if coasting <= limits.shutBelow { return 0 }
        if coasting >= limits.openAbove { return 180 }
        return nil
    }
}

/// The hinge carried from where the grip was let go to the end it settles at: it leaves at the
/// release speed and comes to rest at the end (a cubic Hermite curve), so a flick keeps its
/// momentum and a slow release eases in.
public struct HingeCoast: Equatable, Sendable {
    public let from: Double
    public let to: Double
    /// Degrees per second at release.
    public let velocity: Double
    public let duration: Double

    public struct Timing: Equatable, Sendable {
        public var minimumDuration = 0.3
        public var maximumDuration = 0.7
        /// The speed a release without momentum is carried at, in degrees per second.
        public var restingSpeed = 150.0

        public init() {}
    }

    public init(from: Double, to: Double, velocity: Double, timing: Timing = Timing()) {
        self.from = from
        self.to = to
        // Momentum away from the end is dropped: the hinge turns back toward it from rest.
        let toward = (to - from) * velocity > 0 ? velocity : 0
        // A Hermite curve leaving at speed v covers the distance in about 1.5·d/v without
        // overshooting; a slow release goes at the resting speed.
        let distance = abs(to - from)
        let speed = max(abs(toward), timing.restingSpeed)
        duration = min(max(1.5 * distance / speed, timing.minimumDuration), timing.maximumDuration)
        // Held to the shortest duration, a fast flick would pass the end: it leaves no faster
        // than the curve can take and still come to rest there (3·d/T keeps it monotonic).
        let fastest = 3 * distance / duration
        self.velocity = toward.sign == .minus ? max(toward, -fastest) : min(toward, fastest)
    }

    public func angle(at elapsed: Double) -> Double {
        let t = min(max(elapsed / duration, 0), 1)
        let t2 = t * t, t3 = t2 * t
        let start = 2 * t3 - 3 * t2 + 1
        let slope = t3 - 2 * t2 + t
        let end = -2 * t3 + 3 * t2
        let value = start * from + slope * duration * velocity + end * to
        return min(max(value, min(from, to)), max(from, to))
    }

    public func isFinished(at elapsed: Double) -> Bool { elapsed >= duration }
}
