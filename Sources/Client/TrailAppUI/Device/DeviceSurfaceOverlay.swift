import SwiftUI
import TrailMirror

/// What covers the device area when its screen cannot be used: the device's ladder
/// (`DeviceSurface`) with its words and actions, the same in both apps, then the app's own notices
/// (`DeviceCanvasSlots.notice`). One `CanvasNotice` whose content changes, never its place or
/// size, over the 2D and the 3D mirror alike. Input still preparing or unavailable covers it too,
/// since touch waits for it; only a live screen with something in passing reports in the status
/// pill (`deviceCanvasStatus`).
public struct DeviceSurfaceOverlay<Model: DeviceCanvasModel, Slots: DeviceCanvasSlots>: View {
    let model: Model
    let slots: Slots
    /// The mirror is down long enough to show it (the canvas delays a brief drop).
    let mirrorPaused: Bool
    /// Preparing has lasted long enough to say what it waits for.
    @State private var preparingCardDue = false

    public init(model: Model, slots: Slots, mirrorPaused: Bool) {
        self.model = model
        self.slots = slots
        self.mirrorPaused = mirrorPaused
    }

    /// The most pressing rung: the Mac, then the device, then the mirror.
    private var surface: DeviceSurface? {
        var input = model.surfaceInput
        input.mirrorPaused = mirrorPaused
        return DeviceSurface.resolve(input)
    }

    public var body: some View {
        let current = surface
        let isPreparing = current?.isPreparing ?? false
        ZStack {
            if let surface = current {
                if isPreparing, !preparingCardDue {
                    // The mirror hides its own indicator while a state is over it
                    // (`DeviceMirrorFrame`): this is the only one.
                    DeviceShellLoadingView()
                        .transition(.opacity)
                } else {
                    CanvasNotice { content(surface) }
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            slots.notice(coveredByDevice: current != nil)
        }
        .animation(.snappy(duration: 0.2), value: current)
        .animation(.snappy(duration: 0.2), value: preparingCardDue)
        .deviceSurfaceDelay(isActive: isPreparing, after: DeviceSurfaceTiming.preparingCardDelay, isDue: $preparingCardDue)
    }

    private func content(_ surface: DeviceSurface) -> some View {
        DeviceSurfaceNoticeView(surface, text: DeviceSurfaceWording.text(for: surface, context: model.surfaceContext)) {
            slots.surfaceAccessory(surface)
        } actions: {
            actions(surface)
        }
    }

    @ViewBuilder
    private func actions(_ surface: DeviceSurface) -> some View {
        switch surface {
        case .off:
            VStack(spacing: 12) {
                slots.offActions()
                Button { perform(.start) } label: {
                    Label("surface.start", systemImage: "power")
                }
                .buttonStyle(.glassProminent)
            }
            .frame(maxWidth: .infinity)
        case .workspaceFailed, .inputUnavailable:
            retryButton(.retry)
        case .heldByOtherTrail:
            Button { perform(.takeOver) } label: {
                Label("surface.take_over", systemImage: "arrow.left.arrow.right")
            }
            .buttonStyle(.glassProminent)
        case let .connectedFree(route):
            VStack(spacing: 12) {
                slots.useActions(route: route)
                Button { perform(.use) } label: {
                    Label("surface.use", systemImage: "rectangle.inset.filled.and.person.filled")
                }
                .buttonStyle(.glassProminent)
            }
        case .usageFailed:
            // Retrying a failed use is asking to use the device again.
            retryButton(.use)
            Button { perform(.stopUsing) } label: {
                Label("surface.usage.stop", systemImage: "stop.fill")
            }
        case .mirrorTaken:
            Button { perform(.showScreen) } label: {
                Label("surface.mirror.show_screen", systemImage: "eye")
            }
            .buttonStyle(.glassProminent)
        case let .cameraPermissionRequired(denied):
            if denied {
                Button { perform(.openCameraSettings) } label: {
                    Label("surface.mirror.camera_permission.open_settings", systemImage: "gear")
                }
                .buttonStyle(.glassProminent)
                Button { perform(.retryMirror) } label: {
                    Label("action.retry", systemImage: "arrow.clockwise")
                }
            } else {
                Button { perform(.requestCameraAccess) } label: {
                    Label("surface.mirror.camera_permission.allow", systemImage: "camera")
                }
                .buttonStyle(.glassProminent)
            }
        case let .mirrorLost(failure):
            // Retrying cannot help an Emulator Trail did not boot: only Trail booting it does.
            if failure?.needsTrailBoot == true {
                Button("action.reopen_through_trail") { perform(.reopenThroughTrail) }
                    .buttonStyle(.glassProminent)
            } else {
                retryButton(.retryMirror)
            }
        default:
            EmptyView()
        }
    }

    private func retryButton(_ action: DeviceSurfaceAction) -> some View {
        Button { perform(action) } label: {
            Label("action.retry", systemImage: "arrow.clockwise")
        }
        .buttonStyle(.glassProminent)
    }

    private func perform(_ action: DeviceSurfaceAction) {
        model.perform(.surface(action))
    }
}

/// Where the status pill sits: at the top of the device area, only over a live screen. What it
/// says is the app's (`DeviceCanvasSlots.status`).
public struct DeviceCanvasStatusPlacement<Model: DeviceCanvasModel, Slots: DeviceCanvasSlots>: ViewModifier {
    let model: Model
    let slots: Slots

    public init(model: Model, slots: Slots) {
        self.model = model
        self.slots = slots
    }

    public func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if model.showsLiveScreen {
                slots.status()
                    .padding(.top, 12)
            }
        }
    }
}

extension View {
    public func deviceCanvasStatus<Model: DeviceCanvasModel, Slots: DeviceCanvasSlots>(
        model: Model,
        slots: Slots
    ) -> some View {
        modifier(DeviceCanvasStatusPlacement(model: model, slots: slots))
    }
}
