import AppKit
import SwiftUI
import TrailAppUI
import TrailMirror

@MainActor
enum InstanceMotion {
    static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var short: Animation { .easeOut(duration: reduced ? 0.10 : 0.16) }
    static var turn: Animation? { reduced ? nil : .smooth(duration: 0.32) }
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

/// A build limited to one orientation can still turn its preview. SwiftUI maps
/// pointer locations back to the unchanged viewport in that case.
private struct InstanceQuarterTurn: GeometryEffect {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let scale = 1 - 0.095 * sin(.pi * progress)
        return ProjectionTransform(CGAffineTransform(translationX: size.width / 2, y: size.height / 2)
            .rotated(by: .pi / 2 * progress)
            .scaledBy(x: scale, y: scale)
            .translatedBy(x: -size.width / 2, y: -size.height / 2))
    }
}

struct InstanceScreenLayout {
    let aspect: CGFloat
    let turned: Bool

    init(geometry: MirrorScreenGeometry?, turned: Bool) {
        if let geometry, geometry.viewportWidth > 0, geometry.viewportHeight > 0 {
            aspect = geometry.viewportWidth / geometry.viewportHeight
        } else {
            aspect = 0.46
        }
        self.turned = turned
    }

    func size(in bounds: CGSize) -> CGSize {
        let ratio = turned ? 1 / aspect : aspect
        let height = max(1, min(bounds.height, bounds.width / ratio))
        return CGSize(width: height * ratio, height: height)
    }
}

/// The grid supplies layout anchors. Each visible card owns a single video surface above
/// the scroll view, even while it is moving to or from the expanded position. Reparenting
/// a video view on expansion would detach the decoder and request another keyframe.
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
                    let bounds = CGRect(origin: .zero, size: proxy.size)
                    ForEach(board.shown) { item in
                        let frame = slots[item.id].map { proxy[$0] }
                        if (item.id == promoted || frame?.intersects(bounds) == true),
                           let id = item.deviceID, let owner = state.liveWorkspace(for: id) {
                            InstanceSurface(
                                state: state, item: item, owner: owner, frame: frame,
                                bounds: bounds, promoted: promoted, enlarged: enlarged, reduced: reduce
                            )
                            .zIndex(item.id == promoted ? 1 : 0)
                        }
                    }
                }
                .clipped()
            }
            .overlay {
                if let item = board.single, board.acceptsInput(on: item), let id = item.deviceID,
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

private struct InstanceSurface: View {
    let state: DesktopAppState
    let item: InstanceCard
    let owner: DeviceWorkspaceController
    let frame: CGRect?
    let bounds: CGRect
    let promoted: UUID?
    let enlarged: Bool
    let reduced: Bool

    var body: some View {
        let focused = item.id == promoted
        let available = CGSize(width: max(1, bounds.width - 48), height: max(1, bounds.height - 110))
        let center = CGPoint(x: bounds.midX, y: bounds.midY - 29)
        let target = InstanceScreenLayout(geometry: owner.geometry, turned: item.turned).size(in: available)
        let gridSize = frame?.size ?? target
        let size = focused ? target : gridSize
        let morph = !(reduced || InstanceMotion.reduced) && frame != nil
        let inGrid = !focused || (!enlarged && morph)
        let visible = focused || !enlarged
        let live = owner.stream.hasPresentedFrame && !owner.canvasMirrorIsDown
        let active = promoted == nil || (focused && enlarged && state.instanceBoard.focused == item.id)
        let source = frame.map { CGPoint(x: $0.midX, y: $0.midY) } ?? center

        if owner.showsLiveScreen && item.canExpand {
            screen(size: size, active: active && live)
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
                .scaleEffect(focused && inGrid ? gridSize.height / target.height : 1)
                .position(inGrid ? source : center)
                .opacity(live && visible && (!focused || morph || enlarged) ? 1 : 0)
                .allowsHitTesting(active && live)
                .accessibilityHidden(!active || !live)
                .animation(InstanceMotion.short, value: live)
                .animation(InstanceMotion.turn, value: item.turned)
                .animation(InstanceMotion.turn, value: owner.geometry?.viewportWidth)
        }

        if focused {
            if !live || !owner.showsLiveScreen {
                InstanceProgress(state: state, item: item, owner: owner)
                    .position(center)
                    .opacity(enlarged ? 1 : 0)
            } else {
                Group {
                    if item.usesFoldable {
                        DeviceControls(
                            model: owner, hasCapture: true,
                            isRecording: state.captures.isRecording(deviceID: owner.device.id)
                        ) { glass in
                            DeviceCaptureControls(
                                workspace: owner, glass: glass,
                                openCopy: state.builds.file(for: item).map { _ in { _ = state.openAppCopies([item]) } }
                            )
                        }
                        .frame(width: max(1, bounds.width - 24))
                    } else {
                        InstanceTools(state: state, item: item, workspace: owner)
                            .fixedSize()
                    }
                }
                    .opacity(enlarged ? 1 : 0)
                    .offset(y: enlarged || reduced ? 0 : 8)
                    .position(x: bounds.midX, y: center.y + target.height / 2 + 39)
                    .allowsHitTesting(active)
                    .animation(InstanceMotion.turn, value: item.turned)
            }
        }
    }

    private func screen(size: CGSize, active: Bool) -> some View {
        let board = state.instanceBoard
        let selected = board.acceptsInput(on: item)
        let interactive = active && selected && owner.isReady && !owner.instanceInBackground
        let slots = DesktopCanvasSlots(workspace: owner, allowsScreenInput: interactive)
        return DeviceCanvas(model: owner, slots: slots)
            .screenOnly
            .frame(width: item.turned ? size.height : size.width, height: item.turned ? size.width : size.height)
            .modifier(InstanceQuarterTurn(progress: item.turned ? 1 : 0))
            .frame(width: size.width, height: size.height)
            .background { MirrorWindowVisibility(stream: owner.stream) }
            .environment(\.instanceSelection, InstanceClickSelection(state: state, item: item))
            .overlay {
                if !selected {
                    Color.clear.contentShape(.rect)
                        .onTapGesture { state.selectInstance(item, flags: NSEvent.modifierFlags) }
                        .accessibilityLabel(Text(verbatim: state.builds.title(for: item)))
                        .accessibilityAddTraits(.isButton)
                } else if active, owner.instanceInBackground, !owner.presence.isLocked {
                    Button("app_pill.open", action: owner.resumeInstance)
                        .buttonStyle(.glass)
                        .disabled(owner.applications.isBusy)
                }
            }
            .contextMenu { InstanceContextMenu(state: state, item: item) }
    }
}
