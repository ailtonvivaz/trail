import Foundation
import Observation
import TrailClient
import TrailMirror

extension VisualAccessibilityMode {
    var localizedTitle: LocalizedStringResource {
        switch self {
        case .normal: "accessibility.visual.mode.normal"
        case .blurred: "accessibility.visual.mode.blurred"
        case .protan: "accessibility.visual.mode.protan"
        case .deutan: "accessibility.visual.mode.deutan"
        case .tritan: "accessibility.visual.mode.tritan"
        case .grayscale: "accessibility.visual.mode.grayscale"
        }
    }
}

enum VisualAccessibilityLevelControl: Equatable, Sendable {
    case severity(VisualAccessibilityLevel)
    case intensity(VisualAccessibilityLevel)

    var value: VisualAccessibilityLevel {
        switch self {
        case let .severity(value), let .intensity(value): value
        }
    }

    var localizedTitle: LocalizedStringResource {
        switch self {
        case .severity: "accessibility.visual.severity"
        case .intensity: "accessibility.visual.intensity"
        }
    }
}

@MainActor
@Observable
final class VisualAccessibilityFilterState {
    static let shared = VisualAccessibilityFilterState()

    private(set) var mode: VisualAccessibilityMode
    private(set) var colorSeverity: VisualAccessibilityLevel
    private(set) var blurIntensity: VisualAccessibilityLevel

    init(
        mode: VisualAccessibilityMode = .normal,
        colorSeverity: VisualAccessibilityLevel = .ten,
        blurIntensity: VisualAccessibilityLevel = .five
    ) {
        self.mode = mode
        self.colorSeverity = colorSeverity
        self.blurIntensity = blurIntensity
    }

    var levelControl: VisualAccessibilityLevelControl? {
        if mode.isColorVisionSimulation {
            return .severity(colorSeverity)
        }
        if mode == .blurred {
            return .intensity(blurIntensity)
        }
        return nil
    }

    var effect: VisualAccessibilityEffect {
        VisualAccessibilitySimulation(
            mode: mode,
            colorSeverity: colorSeverity,
            blurIntensity: blurIntensity
        ).resolvedEffect()
    }

    func setMode(_ mode: VisualAccessibilityMode) {
        self.mode = mode
    }

    func setColorSeverity(_ level: VisualAccessibilityLevel) {
        colorSeverity = level
    }

    func setBlurIntensity(_ level: VisualAccessibilityLevel) {
        blurIntensity = level
    }

    func reset() {
        mode = .normal
        colorSeverity = .ten
        blurIntensity = .five
    }
}
