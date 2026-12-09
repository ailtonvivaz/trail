import SwiftUI

/// The presence glow around a silhouette (the device's shell, or the bare picture): a thin bright
/// edge and, behind it, the "soft" light: two lit arcs with a light
/// core on opposite corners that trade places in a slow crossfade while the whole glow breathes,
/// so it moves without spinning. Both loops are SwiftUI repeating animations on opacity; the
/// blurred lights are still recomposited every frame while someone else uses the device (the
/// cost of the look). It is drawn behind the live screen, never over it: a compositing group over
/// the video would flatten the SwiftUI above it. Reduce Motion: still, both lights half lit.
public struct PresenceGlow<Silhouette: View>: View {
    public let color: Color
    @ViewBuilder public let silhouette: () -> Silhouette
    @State private var trades = false
    @State private var breathes = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(color: Color, @ViewBuilder silhouette: @escaping () -> Silhouette) {
        self.color = color
        self.silhouette = silhouette
    }

    public var body: some View {
        silhouette()
            // One silhouette: the artwork's layers cast one edge, not one each.
            .compositingGroup()
            .shadow(color: color.opacity(0.95), radius: 1.5)
            .background { softLight }
            .animation(.smooth(duration: 0.4), value: color)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var softLight: some View {
        ZStack {
            light(angle: 45).opacity(reduceMotion ? 0.5 : (trades ? 0 : 1))
            light(angle: 135).opacity(reduceMotion ? 0.5 : (trades ? 1 : 0))
        }
        .opacity(reduceMotion ? 1 : (breathes ? 1 : 0.7))
        // Follows Reduce Motion while shown, not only as it was when the glow appeared.
        .onChange(of: reduceMotion, initial: true) { _, reduce in
            guard !reduce else {
                var still = Transaction()
                still.disablesAnimations = true
                withTransaction(still) {
                    trades = false
                    breathes = false
                }
                return
            }
            withAnimation(.easeInOut(duration: 4).repeatForever(autoreverses: true)) { trades = true }
            withAnimation(.easeInOut(duration: 2).repeatForever(autoreverses: true)) { breathes = true }
        }
    }

    /// Two lit arcs facing each other across the silhouette (`angle`: where the first one sits),
    /// each a color with a light core, the rest faint, as a tight and a wide blur.
    private func light(angle: Double) -> some View {
        let arc = AngularGradient(
            stops: [
                .init(color: color.opacity(0.08), location: 0),
                .init(color: color, location: 0.1),
                .init(color: .white.opacity(0.85), location: 0.15),
                .init(color: color, location: 0.2),
                .init(color: color.opacity(0.08), location: 0.32),
                .init(color: color.opacity(0.08), location: 0.5),
                .init(color: color, location: 0.6),
                .init(color: .white.opacity(0.85), location: 0.65),
                .init(color: color, location: 0.7),
                .init(color: color.opacity(0.08), location: 0.82),
                .init(color: color.opacity(0.08), location: 1),
            ],
            center: .center,
            angle: .degrees(angle - 54)
        )
        return ZStack {
            arc.mask { silhouette() }.blur(radius: 4)
            arc.mask { silhouette() }.blur(radius: 22).opacity(0.9)
        }
    }
}
