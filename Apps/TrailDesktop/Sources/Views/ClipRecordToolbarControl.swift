import SwiftUI
import TrailMirror

/// What the window toolbar's Record shows for the selected device. The window controller owns it
/// and flips `recording` only after pinning `width` to what the toolbar shows now: the toolbar
/// takes a new intrinsic size at once and never animates it, so the controller steps the width
/// frame by frame while SwiftUI animates the content on the same curve.
@MainActor
@Observable
final class ClipRecordToolbarModel {
    var recording = false
    var startedAt = Date.now
    var isEnabled = false
    /// Record's width while it animates between dot and pill; nil is its natural width.
    var width: CGFloat?
    @ObservationIgnored var toggle: () -> Void = {}

    static let duration: Double = 0.3
    static let animation: Animation = .timingCurve(.easeInOut, duration: duration)
}

/// Record, in the window toolbar between Screenshot and Captures (both stay while recording: a
/// screenshot mid-Clip is still useful). Starting a Clip grows the dot into the recording pill in
/// place, on a translucent red capsule: the dot turns red and pulses, the elapsed time fades in,
/// then a solid red stop. Stopping shrinks it back into the dot.
struct ClipRecordToolbarControl: View {
    @Bindable var model: ClipRecordToolbarModel
    /// Natural width, ignoring the width the toolbar animation pins.
    var measuring = false
    @State private var dotHovered = false
    @State private var stopHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Button {
                if !model.recording { model.toggle() }
            } label: {
                HStack(spacing: 6) {
                    ClipRecordDot(recording: model.recording, hovered: dotHovered)
                    if model.recording {
                        Text(timerInterval: model.startedAt ... .distantFuture, countsDown: false)
                            .font(.subheadline.weight(.medium))
                            .monospacedDigit()
                            .fixedSize()
                            .transition(.opacity)
                    }
                }
                .foregroundStyle(.red)
                .contentShape(.rect)
            }
            .buttonStyle(ClipRecordButtonStyle())
            .onHover { dotHovered = $0 }
            .disabled(!model.isEnabled && !model.recording)
            .help(Text(model.recording ? "captures.recording" : "command.record_screen_help"))
            .accessibilityLabel(Text(model.recording ? "captures.recording" : "command.record_screen"))

            if model.recording {
                Button(action: model.toggle) {
                    Image(symbol: "trail.stop")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.red.opacity(stopHovered ? 0.8 : 1), in: .circle)
                }
                .buttonStyle(ClipRecordButtonStyle())
                .onHover { stopHovered = $0 }
                .help(Text("command.stop_recording"))
                .accessibilityLabel(Text("command.stop_recording"))
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.trailing, model.recording ? 2 : 0)
        .animation(ClipRecordToolbarModel.animation, value: model.recording)
        // Grows from the dot rightwards; mid-resize, what does not fit yet stays inside the item,
        // and the red capsule follows the width the toolbar has now.
        .frame(width: measuring ? nil : model.width, alignment: .leading)
        .clipped()
        .background(.red.opacity(model.recording ? 0.18 : 0), in: .capsule)
        .animation(ClipRecordToolbarModel.animation, value: model.recording)
    }
}

/// Idle: plain like its neighbours; hovered or pressed it turns red over a disc (stronger when
/// pressed). Recording: red, pulsing, no disc (clicking it does nothing then). The same 28pt slot
/// in both states, so the dot never moves inside the pill.
private struct ClipRecordDot: View {
    let recording: Bool
    let hovered: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.clipRecordPressed) private var pressed

    var body: some View {
        let active = !recording && isEnabled && (hovered || pressed)
        Image(symbol: "trail.record")
            .font(.title3.weight(.medium))
            .symbolEffect(.pulse, options: .repeat(.continuous), isActive: recording)
            // Absolute colors: the label around it is tinted red, so a hierarchical `.tertiary`
            // would draw the disabled dot a dim red instead of gray.
            .foregroundStyle(recording || active ? AnyShapeStyle(Color.red)
                : isEnabled ? AnyShapeStyle(Color(nsColor: .labelColor)) : AnyShapeStyle(Color(nsColor: .tertiaryLabelColor)))
            .frame(width: 28, height: 28)
            .background(
                pressed && active ? AnyShapeStyle(.fill.secondary) : AnyShapeStyle(.fill.tertiary.opacity(active ? 1 : 0)),
                in: .circle
            )
            .animation(.easeOut(duration: 0.12), value: active)
    }
}

/// Never dims its label on press (`.plain` turned the white dot almost black); the label draws
/// its own pressed look from `clipRecordPressed`.
private struct ClipRecordButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(configuration.isPressed ? 0.12 : 0)
            .environment(\.clipRecordPressed, configuration.isPressed)
    }
}

extension EnvironmentValues {
    @Entry var clipRecordPressed = false
}
