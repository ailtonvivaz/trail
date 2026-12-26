import SwiftUI
import TrailClient
import TrailMirror

/// Pure `Sendable` responsive fit tiers for the bottom agent control bar.
///
/// Priority keeps Capture visible while morphing the agent pill down gracefully:
/// 1. `[ <logo> <Name> is using | Take Over ]` + Capture
/// 2. `[ <logo> <Name> | Take Over ]` + Capture
/// 3. `[ <logo> <Name>… | Take Over ]` + Capture (only when readable room >= `iconWidth + 85`)
/// 4. `[ <logo> | Take Over ]` + Capture (full sentence in hover tooltip)
/// 5. `[ <logo> | Take Over ]` (drops Capture only as last resort, never while recording)
public enum AgentBarFit: Equatable, Sendable {
    case fullWithCapture
    case compactWithCapture
    case fullOnly
    case compactOnly
    case truncatedWithCapture
    case truncatedOnly
    case iconWithCapture
    case iconOnly

    public var showsName: Bool { self != .iconOnly && self != .iconWithCapture }
    public var showsVerb: Bool { self == .fullWithCapture || self == .fullOnly }
    public var showsCapture: Bool {
        self == .fullWithCapture || self == .compactWithCapture
            || self == .truncatedWithCapture || self == .iconWithCapture
    }

    /// Measures single-line callout medium text without mounting hidden SwiftUI probe views.
    @MainActor
    public static func measureLabelWidth(_ text: String) -> CGFloat {
        PlatformTextMetrics.calloutMediumWidth(text)
    }

    /// Measures ideal widths for the full, name-only, and icon-only agent pill states.
    @MainActor
    public static func pillWidths(
        agentName: String,
        usingSentence: String,
        takeOverTitle: String,
        density: CanvasDensity = .pointer
    ) -> (full: CGFloat, compact: CGFloat, icon: CGFloat) {
        let takeOverWidth = measureLabelWidth(takeOverTitle) + 20 // horizontal padding inside wide button
        let chrome: CGFloat = density == .pointer ? 42 : 52 // leading pad + glyph + divider + spacings + capsule pad
        let icon = chrome + takeOverWidth
        let nameWidth = measureLabelWidth(agentName)
        let fullWidth = measureLabelWidth(usingSentence)
        return (icon + 6 + fullWidth, icon + 6 + nameWidth, icon)
    }

    public nonisolated static func resolve(
        availableWidth: CGFloat,
        fullWidth: CGFloat,
        compactWidth: CGFloat,
        iconWidth: CGFloat,
        captureWidth: CGFloat,
        spacing: CGFloat = 8,
        allowsCapture: Bool,
        mustKeepCapture: Bool
    ) -> Self {
        guard availableWidth > 0, fullWidth > 0, compactWidth > 0 else {
            return (allowsCapture || mustKeepCapture) ? .fullWithCapture : .fullOnly
        }
        let captureTotal = captureWidth > 0 ? captureWidth + spacing : 0
        let minIconWidth = iconWidth > 0 ? iconWidth : 112
        let minReadableNameWidth = minIconWidth + 85

        if allowsCapture || mustKeepCapture {
            if fullWidth + captureTotal <= availableWidth { return .fullWithCapture }
            if compactWidth + captureTotal <= availableWidth { return .compactWithCapture }
            let roomWithCapture = availableWidth - captureTotal
            if roomWithCapture >= minReadableNameWidth { return .truncatedWithCapture }
            if mustKeepCapture || minIconWidth + captureTotal <= availableWidth { return .iconWithCapture }
            return .iconOnly
        } else {
            if fullWidth <= availableWidth { return .fullOnly }
            if compactWidth <= availableWidth { return .compactOnly }
            return availableWidth >= minReadableNameWidth ? .truncatedOnly : .iconOnly
        }
    }
}

/// Bottom glass pill replacing input controls while someone else holds the device:
/// `[ <logo> <Name> is using | Take Over ]`. A single agent with exclusive control, or another
/// Trail on this Mac whose screen this one watches.
public struct AgentControlPill: View {
    /// Who the pill names: the symbol and color it shows them with, and their name.
    public struct Holder: Equatable, Sendable {
        public var systemImage: String
        public var color: MirrorPlatformColor
        public var name: String

        public init(systemImage: String, color: MirrorPlatformColor, name: String) {
            self.systemImage = systemImage
            self.color = color
            self.name = name
        }

        public init(agent: DeviceDriver) {
            let brand = DriverAppearance.brand(for: agent.client)
            self.init(systemImage: brand.symbolName, color: brand.color, name: agent.client.displayName)
        }

        /// Another Trail on this Mac, named as the person tells it apart (its worktree or data
        /// folder), with the symbol the device list gives a device another Trail uses.
        public static func otherTrail(named name: String) -> Holder {
            Holder(systemImage: "trail.person-using", color: .systemOrange, name: name)
        }
    }

    public let holder: Holder
    public var glass: (id: String, namespace: Namespace.ID)?
    /// `false` collapses to `[ <logo> | Take Over ]` with full sentence in the hover tooltip.
    public var showsName = true
    /// `false` hides the verb sentence and shows just the agent's name.
    public var showsVerb = true
    /// Incremented on accidental mirror touch/click/drag: triggers horizontal shake + Take Over highlight.
    public var nudge = 0
    public let onTakeOver: () -> Void

    @State private var highlighted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        agent: DeviceDriver,
        glass: (id: String, namespace: Namespace.ID)? = nil,
        showsName: Bool = true,
        showsVerb: Bool = true,
        nudge: Int = 0,
        onTakeOver: @escaping () -> Void
    ) {
        self.init(
            holder: Holder(agent: agent),
            glass: glass,
            showsName: showsName,
            showsVerb: showsVerb,
            nudge: nudge,
            onTakeOver: onTakeOver
        )
    }

    public init(
        holder: Holder,
        glass: (id: String, namespace: Namespace.ID)? = nil,
        showsName: Bool = true,
        showsVerb: Bool = true,
        nudge: Int = 0,
        onTakeOver: @escaping () -> Void
    ) {
        self.holder = holder
        self.glass = glass
        self.showsName = showsName
        self.showsVerb = showsVerb
        self.nudge = nudge
        self.onTakeOver = onTakeOver
    }

    private var brand: (symbolName: String, color: MirrorPlatformColor) {
        (holder.systemImage, holder.color)
    }

    private var agentName: String {
        holder.name
    }

    public var body: some View {
        ControlPill(glass: glass) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    DeviceSymbol.image(brand.symbolName)
                        .font(.callout)
                        .foregroundStyle(Color(platform: brand.color))
                        .symbolEffect(.pulse, options: .repeating.speed(0.3), isActive: !reduceMotion)
                        .accessibilityHidden(true)
                    if showsName {
                        Group {
                            if showsVerb {
                                Text("control.agent_using \(agentName)")
                                    .lineLimit(1)
                                    .fixedSize()
                            } else {
                                Text(verbatim: agentName)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, showsName ? 0 : 2)
                .help(Text("presence.using.one \(agentName)"))

                Divider().frame(height: 16)

                Button("control.take_over", action: onTakeOver)
                    .buttonStyle(ControlPillButtonStyle(wide: true))
                    .foregroundStyle(.tint)
                    .background(Color.accentColor.opacity(highlighted ? 0.22 : 0), in: .capsule)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                    .help(Text("control.take_over_help"))
            }
        }
        .modifier(ControlPillShake(progress: reduceMotion ? 0 : CGFloat(nudge)))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.36), value: nudge)
        .task(id: nudge) {
            guard nudge > 0 else { return }
            withAnimation(.easeOut(duration: 0.12)) { highlighted = true }
            do {
                try await Task.sleep(for: .milliseconds(450))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.28)) { highlighted = false }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("presence.using.one \(agentName)"))
    }
}

/// Crisp horizontal nudge on the bottom control pill when the person taps a mirror an agent or a Scenario holds.
public struct ControlPillShake: GeometryEffect {
    var progress: CGFloat

    public init(progress: CGFloat) { self.progress = progress }

    public var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    public func effectValue(size: CGSize) -> ProjectionTransform {
        let phase = progress - floor(progress)
        let decay = 1 - phase
        let x = sin(phase * .pi * 5) * 5 * decay
        return ProjectionTransform(CGAffineTransform(translationX: x, y: 0))
    }
}
