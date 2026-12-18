import SwiftUI
import TrailClient
import TrailMirror

/// A Scenario's Run in the place of the device's controls, whoever started it: the steps moving past the
/// current one, or only the current one, and Stop. The bar never moves; the steps open
/// over the device, above it. Stop is always in reach.
public struct ScenarioControlPill: View {
    let run: TrailScenarioRun
    let glass: (id: String, namespace: Namespace.ID)?
    let isStopping: Bool
    /// Bumped by a touch on the locked mirror: shakes the pill.
    let nudge: Int
    /// `false` keeps the bar alone, where the steps would cover the device (Full Screen).
    let showsSteps: Bool
    /// Opens the Scenario; nil where the app has nowhere to show it.
    let open: (() -> Void)?
    let stop: () -> Void

    @AppStorage("scenarioPillShowsSteps") private var isOpen = true
    @Environment(\.canvasDensity) private var density
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .callout) private var textScale: CGFloat = 1
    @State private var width: CGFloat = 300
    @State private var following = ListFollowing()

    public init(
        run: TrailScenarioRun,
        glass: (id: String, namespace: Namespace.ID)? = nil,
        isStopping: Bool,
        nudge: Int,
        showsSteps: Bool = true,
        open: (() -> Void)? = nil,
        stop: @escaping () -> Void
    ) {
        self.run = run
        self.glass = glass
        self.isStopping = isStopping
        self.nudge = nudge
        self.showsSteps = showsSteps
        self.open = open
        self.stop = stop
    }

    private var expanded: Bool { showsSteps && isOpen }
    private var systemImage: String { expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right" }
    private var maximumWidth: CGFloat { density == .pointer ? 300 : 380 }
    /// Under this the count goes and Stop is its symbol.
    private var tightWidth: CGFloat { density == .pointer ? 220 : 290 }
    /// A step's line, which grows with the person's text size.
    private var rowHeight: CGFloat { ((density == .pointer ? 27 : 34) * textScale).rounded() }

    private var barHeight: CGFloat { density.buttonSide + 8 }
    private var current: TrailScenarioRun.Step? { run.steps.isEmpty ? nil : run.steps[run.position - 1] }
    private var isTight: Bool { width < tightWidth }
    private var stepsHeight: CGFloat { ScenarioPillSteps.height(of: run.steps.count, row: rowHeight) }

    public var body: some View {
        Color.clear
            .frame(height: barHeight)
            .overlay(alignment: .bottom) { panel }
            .frame(minWidth: 0, idealWidth: maximumWidth, maxWidth: maximumWidth)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .modifier(ControlPillShake(progress: reduceMotion ? 0 : CGFloat(nudge)))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.36), value: nudge)
            .preference(key: DeviceControlsOverhang.self, value: expanded ? stepsHeight + 1 : 0)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("scenario.pill.label \(run.scenario.name)"))
    }

    /// The steps and the bar on one glass. They never move: opening only grows the glass upward.
    private var panel: some View {
        let shape = BottomPanelShape(
            height: expanded ? stepsHeight + 1 + barHeight : barHeight,
            radius: barHeight / 2
        )
        return VStack(spacing: 0) {
            ScenarioPillSteps(run: run, rowHeight: rowHeight, isShown: expanded, following: $following)
                .opacity(expanded ? 1 : 0)
                .accessibilityHidden(!expanded)
            Rectangle().fill(.separator).frame(height: 1).opacity(expanded ? 1 : 0)
            bar.frame(height: barHeight)
        }
        .clipShape(shape)
        .contentShape(shape)
        .glassEffect(.regular, in: shape)
        .modifier(PillGlassID(glass: glass))
        .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: expanded)
    }

    private var bar: some View {
        HStack(spacing: 6) {
            glyph
            // Open, the current step is in the list and the count takes its place: one view in both
            // states, so it slides there.
            if !expanded {
                sentence.transition(.opacity)
            }
            if expanded || !isTight { count }
            if expanded {
                Spacer(minLength: 4)
                if let open {
                    Button("scenario.pill.open", systemImage: "macwindow", action: open)
                        .help(Text("scenario.pill.open_help"))
                        .transition(.opacity)
                }
            }
            if showsSteps { expandButton }
            Divider().frame(height: 16)
            Button(action: stop) {
                if isTight { Image(systemName: "stop.fill") } else { Text("scenario.stop") }
            }
            .accessibilityLabel(Text("scenario.stop"))
            .buttonStyle(ControlPillButtonStyle(wide: !isTight))
            .foregroundStyle(.tint)
            .fixedSize()
            .disabled(isStopping)
            .help(Text("scenario.pill.stop_help"))
        }
        .font(.callout)
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.leading, 12)
        .padding(.trailing, 4)
    }

    /// A finger gets a whole pill button; the pointer keeps the bar's small symbol.
    @ViewBuilder
    private var expandButton: some View {
        if density == .touch {
            toggleButton.buttonStyle(ControlPillButtonStyle())
        } else {
            toggleButton
        }
    }

    private var toggleButton: some View {
        Button {
            isOpen.toggle()
        } label: {
            Label {
                Text(expanded ? LocalizedStringResource("scenario.pill.collapse") : "scenario.pill.expand")
            } icon: {
                Image(systemName: systemImage)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .help(Text(expanded ? LocalizedStringResource("scenario.pill.collapse_help") : "scenario.pill.expand_help"))
    }

    /// The current step. The next one comes from below as this one leaves at the top, as the list scrolls.
    private var sentence: some View {
        ZStack(alignment: .leading) {
            if let current {
                Group {
                    if let title = current.title { Text(verbatim: title) } else { ScenarioStepWording(current).sentence.textRenderer(ScenarioVariableChips()) }
                }
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.tail)
                .id(current.index)
                .transition(reduceMotion ? .opacity : .push(from: .bottom))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .animation(.smooth(duration: 0.35), value: current?.index)
    }

    private var glyph: some View {
        let agent = run.startedBy.flatMap { $0.isAgent ? DriverAppearance.brand(for: $0.author) : nil }
        return Group {
            if let agent {
                DeviceSymbol.image(agent.symbolName).foregroundStyle(Color(platform: agent.color))
            } else {
                Image(systemName: "play.rectangle").foregroundStyle(.secondary)
            }
        }
        .symbolEffect(.pulse, options: .repeating.speed(0.3), isActive: !reduceMotion)
        .help(
            run.startedBy.flatMap { $0.isAgent ? Text("scenario.pill.agent \($0.displayName)") : nil }
                ?? Text("scenario.pill.label \(run.scenario.name)")
        )
    }

    /// As wide as its longest value, so nothing beside it moves while the steps change. Away from the
    /// current step, a click goes back to it at once.
    private var count: some View {
        let isAway = expanded && following.isPaused
        return Button { following = ListFollowing() } label: {
            Text("scenario.pill.count \(run.steps.count) \(run.steps.count)")
                .hidden()
                .overlay(alignment: expanded ? .leading : .trailing) {
                    Text("scenario.pill.count \(run.position) \(run.steps.count)")
                        .contentTransition(.numericText(value: Double(run.position)))
                }
                .monospacedDigit()
                .fixedSize()
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(isAway ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        .allowsHitTesting(isAway)
        .help(isAway ? Text("scenario.pill.back_to_current") : Text(verbatim: ""))
        .accessibilityHint(isAway ? Text("scenario.pill.back_to_current") : Text(verbatim: ""))
        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: run.position)
    }
}

/// Joins the glass of the device controls it replaces, where there is one.
private struct PillGlassID: ViewModifier {
    let glass: (id: String, namespace: Namespace.ID)?

    func body(content: Content) -> some View {
        if let glass { content.glassEffectID(glass.id, in: glass.namespace) } else { content }
    }
}

/// A rounded rectangle standing on the bottom of its frame, as tall as asked. What is drawn in it keeps
/// one layout; only the outline grows upward.
private struct BottomPanelShape: Shape {
    var height: CGFloat
    let radius: CGFloat

    var animatableData: CGFloat {
        get { height }
        set { height = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let frame = CGRect(x: rect.minX, y: rect.maxY - height, width: rect.width, height: height)
        return Path(roundedRect: frame, cornerRadius: min(radius, height / 2), style: .circular)
    }
}

/// The steps as lyrics: at most five rows, the current one in the middle when there are steps enough around
/// it, blurred away at an edge with more beyond it. It follows the Run until the person scrolls.
private struct ScenarioPillSteps: View {
    let run: TrailScenarioRun
    let rowHeight: CGFloat
    let isShown: Bool
    @Binding var following: ListFollowing
    @State private var position = ScrollPosition()

    private nonisolated static let inset: CGFloat = 6

    nonisolated static func height(of steps: Int, row: CGFloat) -> CGFloat {
        CGFloat(min(max(steps, 1), 5)) * row + 2 * inset
    }

    private var current: Int { run.position - 1 }
    private var height: CGFloat { Self.height(of: run.steps.count, row: rowHeight) }

    /// Rows have one height, so a step's place is known without waiting for the layout.
    private func show(_ step: Int) {
        let end = CGFloat(run.steps.count) * rowHeight + 2 * Self.inset - height
        let centered = Self.inset + CGFloat(step) * rowHeight - (height - rowHeight) / 2
        position.scrollTo(y: min(max(centered, 0), max(end, 0)))
    }

    /// How much of a row is gone at an edge, 0...1; an edge with nothing beyond it hides nothing.
    private nonisolated static func hidden(_ index: Int, of count: Int, row rowHeight: CGFloat, frame: CGRect) -> CGFloat {
        let height = height(of: count, row: rowHeight)
        let offset = inset + CGFloat(index) * rowHeight - frame.minY
        let below = CGFloat(count) * rowHeight + 2 * inset - height - offset
        func fade(_ distance: CGFloat, _ beyond: CGFloat) -> CGFloat {
            (1 - min(max(distance / (rowHeight * 0.8), 0), 1)) * min(max(beyond / rowHeight, 0), 1)
        }
        return max(fade(frame.midY, offset), fade(height - frame.midY, below))
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(run.steps, id: \.index) { step in
                    row(step)
                        .frame(height: rowHeight)
                        .visualEffect { [count = run.steps.count, rowHeight] content, geometry in
                            let hidden = Self.hidden(step.index, of: count, row: rowHeight, frame: geometry.frame(in: .scrollView))
                            return content.blur(radius: hidden * 4).opacity(1 - hidden * 0.75)
                        }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, Self.inset)
        }
        .scrollPosition($position)
        .scrollIndicators(.never)
        .scrollDisabled(!isShown)
        .frame(height: height)
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0), .init(color: .black, location: 0.06),
                    .init(color: .black, location: 0.94), .init(color: .clear, location: 1),
                ],
                startPoint: .top, endPoint: .bottom
            )
        }
        .modifier(FollowsCurrentStep(current: current, isRunning: !run.isFinished, following: $following, show: show))
        // The window may lay the list out after the first position was asked for.
        .onScrollGeometryChange(for: CGSize.self) { geometry in
            CGSize(width: geometry.contentSize.height, height: geometry.containerSize.height)
        } action: { _, size in
            guard !following.isPaused, size.width > size.height else { return }
            show(current)
        }
        .onChange(of: isShown) { _, shown in
            guard !shown else { return }
            following = ListFollowing()
            show(current)
        }
    }

    private func row(_ step: TrailScenarioRun.Step) -> some View {
        HStack(spacing: 8) {
            ScenarioStepMark(index: step.index, verdict: step.verdict).frame(width: rowHeight * 2 / 3)
            Group {
                if let title = step.title { Text(verbatim: title) } else { ScenarioStepWording(step).sentence.textRenderer(ScenarioVariableChips()) }
            }
            .fontWeight(step.index == current ? .semibold : .regular)
            .lineLimit(1)
            .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .opacity(step.verdict == "skipped" ? 0.5 : 1)
        .accessibilityElement(children: .combine)
    }
}
