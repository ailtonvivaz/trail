import Foundation

/// How a Capture leaves in its device frame: what is behind the device, the picture's
/// proportion, the room around the device and, for a video, whether the actions show.
public struct CaptureStyle: Sendable, Hashable {
    public struct RGB: Sendable, Hashable {
        public var red: Double
        public var green: Double
        public var blue: Double

        public init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }
    }

    public enum Background: Sendable, Hashable {
        case color(RGB)
        /// Nothing behind the device: the grid's still sits on its card. Videos always carry a
        /// color; see-through video is parked.
        case none
    }

    /// The picture's proportion, the device centered in it; square unless chosen.
    public enum Aspect: String, CaseIterable, Sendable, Hashable {
        case square
        case portrait
        case fourByFive
        case landscape

        /// Width over height.
        public var ratio: Double {
            switch self {
            case .square: 1
            case .portrait: 9.0 / 16
            case .fourByFive: 4.0 / 5
            case .landscape: 16.0 / 9
            }
        }
    }

    public var background: Background = .color(RGB(red: 0.96, green: 0.96, blue: 0.97))
    public var aspect: Aspect = .square
    /// Room on each side of the device, as a share of the picture's side.
    public var padding = 0.06
    public var showsTouches = true
    /// The mirror's gesture color (the system accent).
    public var touchColor = RGB(red: 0, green: 0.48, blue: 1)

    public init(
        background: Background = .color(RGB(red: 0.96, green: 0.96, blue: 0.97)),
        aspect: Aspect = .square,
        padding: Double = 0.06,
        showsTouches: Bool = true,
        touchColor: RGB = RGB(red: 0, green: 0.48, blue: 1)
    ) {
        self.background = background
        self.aspect = aspect
        self.padding = padding
        self.showsTouches = showsTouches
        self.touchColor = touchColor
    }
}
