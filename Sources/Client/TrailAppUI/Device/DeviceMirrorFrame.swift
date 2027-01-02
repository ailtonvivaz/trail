import SwiftUI
import TrailMirror

/// A live screen without a shell. A device that turns whole (`bareScreenTurns`) turns as soon as
/// the turn is asked or reported; the picture inside turns with it until the turned one arrives.
struct BareScreen<Model: DeviceCanvasModel, Slots: DeviceCanvasSlots>: View {
    let model: Model
    let slots: Slots

    var body: some View {
        if let turns = model.bareScreenTurns {
            HeldDeviceView(shellTurns: 0, heldTurns: turns) {
                CanvasScreen(model: model, slots: slots, turnsWithDevice: true)
            }
        } else {
            CanvasScreen(model: model, slots: slots)
        }
    }
}

/// The device in 2D: its shell around the screen, held at its turn. A foldable with a 3D model
/// shows in `FoldMirrorCanvas` instead, and this view fades out under it.
struct DeviceMirrorFrame<Model: DeviceCanvasModel, Slots: DeviceCanvasSlots>: View {
    let model: Model
    let slots: Slots

    /// Live states show the mirror on the screen; every other state an empty screen.
    /// Both go through the same shell view, so loading → live only swaps the screen content
    /// and the shell, bars and layout never rebuild.
    let isLive: Bool
    @Environment(\.mirrorPaused) private var mirrorPaused
    @Environment(\.heldDeviceUpright) private var upright

    private var foldMirror: FoldMirrorController? { model.canvasFoldDriver?.mirror }

    var body: some View {
        // A foldable shows in 3D over the whole canvas (`DeviceCanvas`), live or at rest
        // offline; until its model shows, only the loading indicator (never the 2D shell, which
        // stays only for a foldable without a 3D model on this device).
        Group {
            if foldMirror?.waitingForThreeD == true {
                // One indicator at a time: with a state over the device, the overlay shows it
                // (its own indicator, or the card once due).
                DeviceShellLoadingView().opacity(hasSurface ? 0 : 1)
            } else {
                mirror2D
            }
        }
            .opacity(1 - fold3DOpacity)
            // Touching a picture that is not live would act blind.
            .allowsHitTesting(fold3DOpacity < 0.5 && !mirrorPaused)
            .environment(\.mirrorTakesInput, fold3DOpacity < 0.5 && !mirrorPaused)
    }

    private var hasSurface: Bool {
        var input = model.surfaceInput
        input.mirrorPaused = mirrorPaused
        return DeviceSurface.resolve(input) != nil
    }

    private var fold3DOpacity: Double {
        guard let foldMirror else { return 0 }
        return isLive || foldMirror.showsCachedFrame || foldMirror.restsOffline
            ? foldMirror.threeDOpacity : 0
    }

    private var mirror2D: some View {
        Group {
            // The frame carries its own screen geometry, so it shows from the first resolution,
            // before the live geometry arrives; a later geometry only hides a frame it does not fit.
            // A shell drawn for the other quarter turn stays until the turned one resolves,
            // turned to match: the device never shows bare.
            if let frame = model.deviceFrame.frame,
               model.screenGeometry?.fitsSameDevice(as: frame.screenGeometry) ?? true {
                let shellTurns = frame.screenGeometry.isFoldable ? 0 : frame.screenGeometry.contentRotation.rawValue
                HeldDeviceView(shellTurns: shellTurns, heldTurns: model.heldQuarterTurns, upright: upright) {
                    DeviceShellView(
                        frame: frame,
                        onHardwareButton: isLive ? { [model] button, phase in
                            if model.refusesInput {
                                if phase == .down { model.notifyBlockedInput() }
                                return
                            }
                            model.hardwareButton(button, phase: phase)
                        } : nil,
                        // An agent, a Scenario or another Trail holds the device: the ring around it.
                        presenceGlow: isLive ? (model.watchedTrailName != nil ? .systemOrange : model.presence.ringColor) : nil
                    ) { _ in
                        screenContent(shellTurns: shellTurns)
                    } fallback: {
                        screenContent(shellTurns: nil)
                    }
                }
                // A new shell (the first live one replacing the stopped device's, a resolved
                // turn) takes its size at once: an animation the canvas runs for a state change
                // in the same update would otherwise stretch the device between the two.
                .transaction(value: frame.revision) { $0.animation = nil }
            } else if model.deviceFrame.isResolvingFirstFrame {
                // First resolution for this device: a discreet indicator, never a bare screen
                // that would flash before the shell arrives; the overlay's when a state is over it.
                DeviceShellLoadingView().opacity(hasSurface ? 0 : 1)
            } else {
                // A raw screen is the only honest fallback while real provider artwork is unavailable.
                // Never synthesize a generic bezel: frame geometry must come from TrailClient.
                if isLive, model.canvasDevice.platform == .android, model.canvasDevice.isPhysical {
                    // The mirror turns as soon as the turn is asked or reported; each picture
                    // inside keeps the turn it was drawn at (turning with the device) until the
                    // turned epoch arrives.
                    HeldDeviceView(shellTurns: 0, heldTurns: model.physicalAndroidHeldTurns) {
                        CanvasScreen(model: model, slots: slots, turnsWithDevice: true)
                    }
                } else if isLive {
                    BareScreen(model: model, slots: slots)
                } else {
                    screenContent(shellTurns: nil)
                }
            }
        }
    }

    /// `shellTurns`: the quarter turn the shell around the screen is drawn at, nil without one.
    @ViewBuilder
    private func screenContent(shellTurns: Int?) -> some View {
        if isLive {
            CanvasScreen(model: model, slots: slots, shellTurns: shellTurns)
        } else if DeviceScreenBackdrop.resolve(
            isLive: false,
            hasShell: shellTurns != nil,
            hasPresentedFrame: false
        ) == .notRunning {
            // A screen that is not running is dark, as on the device; its state reports in the
            // notice over the device (`DeviceSurfaceOverlay`).
            Color(white: 0.1)
        } else {
            // Without a shell there is no screen to darken: the canvas stays the canvas, never a
            // block of another color behind the notice.
            Color.clear
        }
    }
}
