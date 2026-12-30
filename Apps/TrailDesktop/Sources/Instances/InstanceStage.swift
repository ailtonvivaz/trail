import AppKit
import SwiftUI
import TrailAppUI
import TrailMirror

@MainActor
enum InstanceMotion {
    static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var short: Animation { .easeOut(duration: reduced ? 0.10 : 0.16) }
    /// As long as the device takes to turn (`HeldDeviceView`), so a card's screen keeps its size.
    static var turn: Animation? { reduced ? nil : .smooth(duration: 0.45) }
    static var reflow: Animation? { reduced ? nil : .smooth(duration: 0.32) }
    static var zoom: Animation { reduced ? short : .smooth(duration: 0.38) }
    static var card: AnyTransition {
        reduced ? .opacity : .asymmetric(
            insertion: .scale(scale: 0.955).combined(with: .opacity)
                .animation(.smooth(duration: 0.22).delay(0.085)),
            removal: .scale(scale: 0.97).combined(with: .opacity)
                .animation(.easeOut(duration: 0.14))
        )
    }
}

struct InstanceSlots: PreferenceKey {
    static var defaultValue: [UUID: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [UUID: Anchor<CGRect>], nextValue: () -> [UUID: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct InstanceScreenLayout {
    let aspect: CGFloat

    /// `turns`: how the device is held, ahead of the geometry while it turns.
    init(geometry: MirrorScreenGeometry?, turns: Int? = nil) {
        if let geometry, geometry.viewportWidth > 0, geometry.viewportHeight > 0 {
            let shown = geometry.viewportWidth / geometry.viewportHeight
            aspect = turns.map { $0.isMultiple(of: 2) ? min(shown, 1 / shown) : max(shown, 1 / shown) } ?? shown
        } else {
            aspect = 0.46
        }
    }

    func size(in bounds: CGSize) -> CGSize {
        let height = max(1, min(bounds.height, bounds.width / aspect))
        return CGSize(width: height * aspect, height: height)
    }
}

/// The grid, and over it the expanded app: the same canvas as any device's, grown from its card.
/// A stream has one video layer, which goes to the view that shows it last and back, so neither
/// way waits for a new picture.
struct InstanceStage: View {
    let state: DesktopAppState
    let board: InstanceBoard
    @State private var returning: UUID?
    @State private var enlarged = false
    @Environment(\.accessibilityReduceMotion) private var reduce

    private var promoted: UUID? { board.focused ?? returning }

    var body: some View {
        InstanceGrid(state: state, board: board, promoted: promoted)
            .scrollDisabled(promoted != nil)
            .allowsHitTesting(promoted == nil)
            .accessibilityHidden(promoted != nil)
            .opacity(enlarged ? 0 : 1)
            .overlayPreferenceValue(InstanceSlots.self) { slots in
                GeometryReader { proxy in
                    if let item = promoted.flatMap(board.card), let id = item.deviceID, let owner = state.liveWorkspace(for: id) {
                        InstanceExpanded(
                            state: state, owner: owner, source: slots[item.id].map { proxy[$0] },
                            bounds: CGRect(origin: .zero, size: proxy.size), enlarged: enlarged, reduced: reduce
                        )
                        .id(item.id)
                    }
                }
            }
            .overlay {
                if promoted == nil, let item = board.single, board.acceptsInput(on: item), let id = item.deviceID,
                   let owner = state.liveWorkspace(for: id) {
                    DesktopSurfaceNotice(workspace: owner, coveredByDevice: false)
                        .id(id)
                }
            }
            .onChange(of: board.focused, initial: true) { old, id in
                if let id {
                    returning = id
                    DispatchQueue.main.async {
                        guard board.focused == id else { return }
                        withAnimation(InstanceMotion.zoom) { enlarged = true }
                    }
                } else if let old, returning == old {
                    withAnimation(InstanceMotion.zoom, completionCriteria: .removed) {
                        enlarged = false
                    } completion: {
                        if board.focused == nil, returning == old { returning = nil }
                    }
                }
            }
    }
}

struct InstanceClickSelection: Equatable {
    let state: DesktopAppState
    let item: InstanceCard

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.state === rhs.state && lhs.item === rhs.item }

    @MainActor func consumeModifiedClick() -> Bool {
        guard state.instanceBoard.focused == nil else { return false }
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        guard !flags.intersection([.command, .shift]).isEmpty else { return false }
        state.selectInstance(item, flags: flags)
        return true
    }
}

/// The expanded app in the canvas every device has.
private struct InstanceExpanded: View {
    let state: DesktopAppState
    let owner: DeviceWorkspaceController
    /// The app's screen in the grid; nil when its card is scrolled away.
    let source: CGRect?
    let bounds: CGRect
    let enlarged: Bool
    let reduced: Bool

    var body: some View {
        // The rows over and under the device, whose heights are equal, keep it centered.
        let rows = 2 * (2 * DeviceCanvasLayout.margin + 38)
        let room = CGSize(
            width: max(1, bounds.width - 2 * DeviceCanvasLayout.margin), height: max(1, bounds.height - rows)
        )
        let target = InstanceScreenLayout(geometry: owner.geometry, turns: owner.bareScreenTurns).size(in: room)
        let morph = !(reduced || InstanceMotion.reduced) && source != nil
        let shrunk = !enlarged && morph

        DeviceCanvasView(workspace: owner, openFiles: { state.openAppBuild($0) }, paintsBackground: false, hidesPills: !enlarged)
            .frame(width: bounds.width, height: bounds.height)
            .scaleEffect(shrunk ? (source?.height ?? target.height) / target.height : 1)
            .position(
                x: shrunk ? source?.midX ?? bounds.midX : bounds.midX,
                y: shrunk ? source?.midY ?? bounds.midY : bounds.midY
            )
            .opacity(enlarged || morph ? 1 : 0)
            .allowsHitTesting(enlarged)
            .accessibilityHidden(!enlarged)
    }
}

extension View {
    /// Whether any part of the view shows in its scroll view: at first, and on every change.
    func onScrolledIntoView(_ action: @escaping (Bool) -> Void) -> some View {
        onGeometryChange(for: Bool.self) { proxy in
            guard let shown = proxy.bounds(of: .scrollView) else { return true }
            return shown.intersects(CGRect(origin: .zero, size: proxy.size))
        } action: {
            action($0)
        }
    }
}

/// An app's screen in its card. Inside the scroll view, so the wheel over it scrolls the grid.
struct InstanceSurface: View {
    let state: DesktopAppState
    let item: InstanceCard
    let owner: DeviceWorkspaceController
    let size: CGSize
    /// Off while an app is expanded over the grid.
    let active: Bool
    @State private var inView = true

    var body: some View {
        let live = owner.stream.hasPresentedFrame && !owner.canvasMirrorIsDown
        let selected = state.instanceBoard.acceptsInput(on: item)
        let interactive = active && live && selected && owner.isReady
            && (!owner.instanceInBackground || owner.device.showsHomeScreen)
        let slots = DesktopCanvasSlots(workspace: owner, allowsScreenInput: interactive)
        DeviceCanvas(model: owner, slots: slots)
            .screenOnly
            .environment(\.mirrorTakesInput, interactive)
            .frame(width: size.width, height: size.height)
            .background {
                MirrorWindowVisibility(
                    stream: owner.stream, hidden: state.instanceBoard.hiddenReason(inView: inView),
                    maximumFramesPerSecond: state.instanceBoard.maximumFramesPerSecond(for: item)
                )
            }
            .onScrolledIntoView { inView = $0 }
            .environment(\.instanceSelection, InstanceClickSelection(state: state, item: item))
            .overlay {
                if !selected {
                    Color.clear.contentShape(.rect)
                        .onTapGesture { state.selectInstance(item, flags: NSEvent.modifierFlags) }
                        .accessibilityLabel(Text(verbatim: state.builds.title(for: item)))
                        .accessibilityAddTraits(.isButton)
                } else if active, owner.instanceInBackground, !owner.device.showsHomeScreen, !owner.presence.isLocked {
                    Button("app_pill.open", action: owner.resumeInstance)
                        .buttonStyle(.glass)
                        .disabled(owner.applications.isBusy)
                }
            }
            .overlay(alignment: .bottom) {
                if active, live {
                    if case let .inputUnavailable(error) = owner.state {
                        Button("action.retry") { owner.retry() }
                            .help(Text(error.localizationKey))
                            .padding(.bottom, 8)
                    } else if let toast = owner.canvasToast {
                        CanvasToastView(toast: toast)
                            .id(toast.id)
                            .padding(.bottom, 8)
                            .transition(.opacity)
                    }
                }
            }
            .contextMenu { InstanceContextMenu(state: state, item: item) }
            .opacity(live ? 1 : 0)
            .allowsHitTesting(active && live)
            .accessibilityHidden(!active || !live)
            .animation(InstanceMotion.short, value: live)
            .animation(InstanceMotion.turn, value: size)
    }
}
