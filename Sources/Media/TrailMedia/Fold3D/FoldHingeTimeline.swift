import Foundation

/// The fold clip's hinge opening measured at every sample, and its inverse: which clip time
/// shows a given hinge angle. The clip is not assumed linear; the angles come from the model's
/// own skinned geometry.
public struct FoldHingeTimeline: Hashable, Sendable {
    /// Seconds between consecutive samples.
    public let sampleInterval: Double
    /// The opening (180 = flat, 0 = closed) at each sample, from the clip start, non-increasing.
    public let angles: [Double]

    /// Keeps the samples up to the first one that reaches the closed end: a clip that holds the
    /// closed pose afterwards would make the inverse ambiguous. Returns nil when the samples do
    /// not describe a closing fold.
    public init?(sampleInterval: Double, angles measured: [Double], toleranceDegrees: Double = 0.5) {
        guard sampleInterval > 0, sampleInterval.isFinite, measured.count >= 2,
              measured.allSatisfy(\.isFinite)
        else { return nil }
        guard let minimum = measured.min(),
              let end = measured.firstIndex(where: { $0 <= minimum + toleranceDegrees * 0.01 })
        else { return nil }
        let kept = Array(measured[...end])
        guard kept.count >= 2, kept[0] - kept[kept.count - 1] > 90 else { return nil }
        // Tiny non-monotonic jitter from float noise is flattened, a real reversal is rejected.
        var monotonic = [kept[0]]
        for angle in kept.dropFirst() {
            guard angle <= monotonic[monotonic.count - 1] + toleranceDegrees else { return nil }
            monotonic.append(min(angle, monotonic[monotonic.count - 1]))
        }
        self.sampleInterval = sampleInterval
        self.angles = monotonic
    }

    public var duration: Double {
        Double(angles.count - 1) * sampleInterval
    }

    public var openAngle: Double { angles[0] }
    public var closedAngle: Double { angles[angles.count - 1] }

    public func hingeAngle(atClipTime time: Double) -> Double {
        let position = min(max(time / sampleInterval, 0), Double(angles.count - 1))
        let lower = Int(position.rounded(.down))
        let upper = min(lower + 1, angles.count - 1)
        let fraction = position - Double(lower)
        return angles[lower] + (angles[upper] - angles[lower]) * fraction
    }

    /// The earliest clip time that shows `angle`, clamped to the clip's range.
    public func clipTime(forHingeAngle angle: Double) -> Double {
        guard angle < openAngle else { return 0 }
        guard angle > closedAngle else { return duration }
        for index in 1 ..< angles.count where angles[index] <= angle {
            let previous = angles[index - 1]
            let current = angles[index]
            let span = previous - current
            let fraction = span > 0 ? (previous - angle) / span : 0
            return (Double(index - 1) + fraction) * sampleInterval
        }
        return duration
    }
}
