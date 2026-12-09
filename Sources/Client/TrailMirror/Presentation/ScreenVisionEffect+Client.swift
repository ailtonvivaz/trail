import TrailClient
import TrailMedia

extension VisualAccessibilityEffect {
    /// Over the last frame while the mirror is down: out of focus enough to read as not live.
    public static let pausedMirror = VisualAccessibilityEffect.gaussianBlur(
        standardDeviation: VisualAccessibilitySimulation.maximumBlurStandardDeviation * 2
    )
}

extension ScreenVisionEffect {
    /// The vision simulation a mirror applies, as the screen writer draws it.
    public init(_ effect: VisualAccessibilityEffect) {
        switch effect {
        case .none: self = .none
        case let .colorMatrix(matrix): self = .colorMatrix(matrix.values)
        case let .gaussianBlur(standardDeviation): self = .gaussianBlur(standardDeviation: standardDeviation)
        }
    }
}
