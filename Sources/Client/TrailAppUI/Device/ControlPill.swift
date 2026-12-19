import SwiftUI

/// A glass pill of canvas controls (Home, Rotate, poses, and the Desktop's own pills). Sizes follow
/// `canvasDensity`, so the same pill is 30 pt on the Mac and 44 pt under a finger.
public struct ControlPill<Content: View>: View {
    /// Names the pill's glass inside a `GlassEffectContainer`, so pills that come and go morph
    /// out of and into their neighbours instead of popping.
    var glass: (id: String, namespace: Namespace.ID)?
    /// `.vertical` stacks the controls in a column (the Location map's zoom); same buttons, hover and glass.
    var axis: Axis
    @ViewBuilder var content: () -> Content

    public init(
        axis: Axis = .horizontal,
        glass: (id: String, namespace: Namespace.ID)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.axis = axis
        self.glass = glass
        self.content = content
    }

    public var body: some View {
        ControlGroup {
            content()
        }
        .controlGroupStyle(ControlPillControlGroupStyle(glass: glass, axis: axis))
    }
}

extension EnvironmentValues {
    /// The pills come and go as material (`.materialize`) instead of morphing: a detached window's
    /// chrome hiding while the pointer is away.
    @Entry public var controlPillMaterializes = false
    /// The pills' glass: `.clear` everywhere but over a window with no background of its own,
    /// where it is `.regular`, readable on any desktop.
    @Entry public var controlPillRegularGlass = false
}

/// A glass pill of density-sized controls; a pill with a slider keeps the same height as the others.
struct ControlPillControlGroupStyle: ControlGroupStyle {
    var glass: (id: String, namespace: Namespace.ID)?
    var axis: Axis = .horizontal
    @Environment(\.canvasDensity) private var density
    @Environment(\.controlPillMaterializes) private var materializes
    @Environment(\.controlPillRegularGlass) private var regularGlass

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        let pill = stack(configuration)
        .buttonStyle(ControlPillButtonStyle())
        .padding(4)
        .glassEffect(regularGlass ? .regular : .clear)
        .glassEffectTransition(materializes ? .materialize : .matchedGeometry)
        if let glass {
            pill.glassEffectID(glass.id, in: glass.namespace)
        } else {
            pill
        }
    }
}

extension ControlPillControlGroupStyle {
    @ViewBuilder
    fileprivate func stack(_ configuration: Configuration) -> some View {
        if axis == .vertical {
            VStack(spacing: density.buttonSpacing) { configuration.content }
                .frame(minWidth: density.buttonSide)
        } else {
            HStack(spacing: density.buttonSpacing) { configuration.content }
                .frame(minHeight: density.buttonSide)
        }
    }
}

public struct ControlPillButtonStyle: ButtonStyle {
    /// Title and icon in a capsule instead of a lone icon in a circle.
    var wide = false
    /// A toggle's on state (`ControlPillToggleStyle`): the circle filled in the tint.
    var isOn = false
    /// The symbol drawn in the tint: the choice in effect among its neighbours (the pose the
    /// device rests in). Said here, never by a foreground style set from outside, which a custom
    /// style's label does not inherit on iOS.
    var isTinted = false
    /// The button's height (its circle's diameter); `nil` is the density's. A pill's end buttons take the pill's
    /// inner height, so they sit concentric with it (`CanvasStatusPill.trailingButtons`).
    var side: CGFloat?

    public init(wide: Bool = false, isOn: Bool = false, isTinted: Bool = false, side: CGFloat? = nil) {
        self.wide = wide
        self.isOn = isOn
        self.isTinted = isTinted
        self.side = side
    }

    public func makeBody(configuration: Configuration) -> some View {
        ControlPillButton(configuration: configuration, wide: wide, isOn: isOn, isTinted: isTinted, side: side)
    }
}

/// A toggle in the pill, as `.toggleStyle(.button)` but with the pill's own circle: the same size
/// and hover as its buttons, filled in the tint while on. The native button toggle draws its own
/// smaller bordered circle, and the pill's button style hides its on state.
public struct ControlPillToggleStyle: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: { configuration.label }
            .buttonStyle(ControlPillButtonStyle(isOn: configuration.isOn))
            .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

/// A custom style draws its own disabled look: dimmed like a native control, and no hover.
private struct ControlPillButton: View {
    let configuration: ButtonStyleConfiguration
    let wide: Bool
    var isOn = false
    var isTinted = false
    var side: CGFloat?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.canvasDensity) private var density

    private var buttonSide: CGFloat { side ?? density.buttonSide }
    @State private var isHovering = false

    var body: some View {
        if wide {
            label
                .labelStyle(.titleAndIcon)
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 10)
                .frame(height: buttonSide)
                .contentShape(.capsule)
                .background(highlight, in: .capsule)
        } else {
            label
                .labelStyle(.iconOnly)
                .font(iconFont)
                .frame(width: buttonSide, height: buttonSide)
                .contentShape(.circle)
                .background(highlight, in: .circle)
                .background { if isOn { Circle().fill(.tint) } }
        }
    }

    /// The Mac keeps the text style it always drew (`title3`, which follows the user's text size);
    /// a finger gets the density's fixed symbol size.
    private var iconFont: Font {
        // In a pill (its own side) the glyph steps down to the pill's text size.
        if side != nil { return .callout }
        return density == .pointer ? .title3 : .system(size: density.symbolSize)
    }

    private var label: some View {
        configuration.label
            .foregroundStyle(
                !isEnabled ? AnyShapeStyle(.tertiary)
                    : isOn ? AnyShapeStyle(.white)
                    : isTinted ? AnyShapeStyle(.tint)
                    : AnyShapeStyle(.foreground)
            )
            .onHover { isHovering = $0 }
    }

    private var highlight: some ShapeStyle {
        .secondary.opacity(!isEnabled ? 0 : configuration.isPressed ? 1 : isHovering ? 0.5 : 0)
    }
}
