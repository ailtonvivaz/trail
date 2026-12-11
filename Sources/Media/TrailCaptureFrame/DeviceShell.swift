import Foundation

/// A device's frame artwork as the daemon resolves it: the shell around the screen, in points,
/// with the screen's opening and the layers drawn under and over it.
public struct DeviceShell: Sendable, Hashable {
    public enum Role: String, Sendable, Hashable {
        case underlay
        case overlay
        case mask
    }

    public struct Layer: Sendable, Hashable {
        public let role: Role
        /// Masks only: true where the image's alpha is screen, false where it hides the screen.
        public let maskShowsScreen: Bool
        /// The part of the image to draw, in its pixels.
        public let sourceRect: CGRect
        /// Where it goes, in the frame's points.
        public let destinationRect: CGRect
        /// PNG (or any ImageIO format).
        public let data: Data

        public init(role: Role, maskShowsScreen: Bool, sourceRect: CGRect, destinationRect: CGRect, data: Data) {
            self.role = role
            self.maskShowsScreen = maskShowsScreen
            self.sourceRect = sourceRect
            self.destinationRect = destinationRect
            self.data = data
        }
    }

    public let frameSize: CGSize
    /// The screen's opening, in the frame's points (top-left origin).
    public let displayRect: CGRect
    /// top-left, top-right, bottom-right, bottom-left, in points.
    public let cornerRadii: [CGFloat]
    /// Clockwise quarter turns the artwork is drawn at from the panel's portrait.
    public let quarterTurns: Int
    public let layers: [Layer]

    public init(
        frameSize: CGSize,
        displayRect: CGRect,
        cornerRadii: [CGFloat],
        quarterTurns: Int,
        layers: [Layer]
    ) {
        self.frameSize = frameSize
        self.displayRect = displayRect
        self.cornerRadii = cornerRadii
        self.quarterTurns = quarterTurns
        self.layers = layers
    }
}
