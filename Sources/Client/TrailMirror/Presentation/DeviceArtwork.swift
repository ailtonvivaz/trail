import SwiftUI

/// A 32 pt disc carrying the device's hardware symbol; a running device gets the colored screen.
public struct DeviceArtwork: View {
    let symbol: String
    let isActive: Bool
    @Environment(\.backgroundProminence) private var prominence

    public init(symbol: String, isActive: Bool) {
        self.symbol = symbol
        self.isActive = isActive
    }

    public var body: some View {
        let emphasized = prominence == .increased
        ZStack {
            Circle()
                .fill(background(emphasized: emphasized))
            DeviceSymbol.image(symbol)
                .resizable()
                .symbolRenderingMode(.palette)
                .foregroundStyle(outline(emphasized: emphasized), fill(emphasized: emphasized))
                .fontWeight(.thin)
                .aspectRatio(contentMode: .fit)
                .frame(width: 21, height: 21)
        }
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
    }

    private func background(emphasized: Bool) -> AnyShapeStyle {
        if emphasized { return isActive ? AnyShapeStyle(.secondary) : AnyShapeStyle(.quaternary) }
        return AnyShapeStyle(isActive ? Color.artworkActiveDisc : Color.artworkInactiveDisc)
    }

    private func outline(emphasized: Bool) -> AnyShapeStyle {
        if isActive { return AnyShapeStyle(Color.black) }
        return emphasized ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.artworkInactiveOutline)
    }

    private func fill(emphasized: Bool) -> AnyShapeStyle {
        guard isActive else {
            return emphasized ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color.artworkInactiveScreen)
        }
        return AnyShapeStyle(LinearGradient(
            colors: [
                Color.blue.mix(with: .white, by: 0.13, in: .perceptual),
                Color.cyan.mix(with: .white, by: 0.13, in: .perceptual),
            ],
            startPoint: .top,
            endPoint: .bottom
        ))
    }
}

private extension Color {
    #if canImport(AppKit)
    static var artworkActiveDisc: Color { Color(nsColor: .controlColor) }
    static var artworkInactiveDisc: Color { Color(nsColor: .tertiarySystemFill) }
    static var artworkInactiveOutline: Color { Color(nsColor: .tertiaryLabelColor) }
    static var artworkInactiveScreen: Color { Color(nsColor: .secondarySystemFill) }
    #else
    static var artworkActiveDisc: Color { Color(uiColor: .secondarySystemFill) }
    static var artworkInactiveDisc: Color { Color(uiColor: .tertiarySystemFill) }
    static var artworkInactiveOutline: Color { Color(uiColor: .tertiaryLabel) }
    static var artworkInactiveScreen: Color { Color(uiColor: .secondarySystemFill) }
    #endif
}
