import SwiftUI

/// How big the device canvas draws its controls: the one place where the Desktop and the phone or
/// tablet differ in the canvas. Layout and behavior are the same; only the metrics follow the input.
///
/// Read it from the environment (`@Environment(\.canvasDensity)`); each app keeps the platform
/// default and a preview or a test can set either.
public enum CanvasDensity: Sendable, Hashable {
    /// A pointer drives the canvas (the Mac, or an iPad with a trackpad only by choice).
    case pointer
    /// A finger drives the canvas.
    case touch

    /// The density of the platform the app runs on.
    public static var platformDefault: CanvasDensity {
        #if os(macOS)
            .pointer
        #else
            .touch
        #endif
    }

    /// Side of a control button in a canvas pill.
    public var buttonSide: CGFloat {
        switch self {
        case .pointer: 30
        case .touch: 44
        }
    }

    /// Point size of the symbol inside a control button.
    public var symbolSize: CGFloat {
        switch self {
        case .pointer: 13
        case .touch: 17
        }
    }

    /// Space between two buttons of a pill.
    public var buttonSpacing: CGFloat {
        switch self {
        case .pointer: 4
        case .touch: 4
        }
    }
}

extension EnvironmentValues {
    /// The density the device canvas draws its controls at.
    @Entry public var canvasDensity: CanvasDensity = .platformDefault
}
