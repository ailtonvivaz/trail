import SwiftUI
import TrailMirror

/// Under the device, apart from Capture: hears or silences the device on this Mac, with a small wave of
/// what it plays. Shown only while there is something to decide (`SoundOutputController.showsControl`).
struct SoundControlPill: View {
    let sound: SoundOutputController
    let glass: (id: String, namespace: Namespace.ID)
    /// The agent whose use keeps the device silent, for the help tag.
    let agentName: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let silent = sound.isSilent
        ControlPill(glass: glass) {
            Button { sound.setMuted(!silent) } label: {
                Label {
                    Text(silent ? LocalizedStringResource("sound.unmute") : LocalizedStringResource("sound.mute"))
                } icon: {
                    // On unmute, draw the two waves in order. Only SoundWave tracks the live level.
                    KeyframeAnimator(initialValue: 1.0, trigger: silent) { progress in
                        DeviceSymbol.image(
                            silent ? "trail.sound-off" : "trail.sound",
                            variableValue: silent || reduceMotion ? nil : progress
                        )
                        .symbolVariableValueMode(.draw)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace.magic(fallback: .downUp)))
                        .animation(reduceMotion ? nil : .default, value: silent)
                    } keyframes: { _ in
                        MoveKeyframe(0.0)
                        LinearKeyframe(1.0, duration: 0.4)
                    }
                }
            }
            .help(Text(help(silent: silent)))
            if sound.level != nil { SoundWave(sound: sound) }
        }
    }

    private func help(silent: Bool) -> LocalizedStringResource {
        guard silent else { return "sound.mute_help" }
        if sound.state?.silence == "agent" {
            if let agentName { return "sound.unmute_help.agent \(agentName)" }
            if let recent = sound.state?.recentAgent { return "sound.unmute_help.recent_agent \(recent)" }
        }
        return "sound.unmute_help"
    }

    /// The most the pill takes: the button and the wave.
    static func width(buttonSide: CGFloat, buttonSpacing: CGFloat) -> CGFloat {
        DeviceControlsFit.iconPillWidth(slots: 1, buttonSide: buttonSide, buttonSpacing: buttonSpacing)
            + buttonSpacing + SoundWave.width + SoundWave.trailing
    }
}

/// The last half second of the device's level. Flat between phrases, never gone, so the pill keeps its width.
private struct SoundWave: View {
    static let trailing: CGFloat = 8
    static let width: CGFloat = CGFloat(bars) * barWidth + CGFloat(bars - 1) * gap
    private static let bars = 5
    private static let barWidth: CGFloat = 1.5
    private static let gap: CGFloat = 1.5
    /// With Reduce Motion the bars keep one shape while there is sound.
    private static let still: [Double] = [0.4, 0.8, 1, 0.6, 0.3]

    let sound: SoundOutputController
    @State private var heights = [Double](repeating: 0, count: bars)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: Self.gap) {
            ForEach(0 ..< Self.bars, id: \.self) { bar in
                Capsule().frame(width: Self.barWidth, height: 2 + 12 * heights[bar])
            }
        }
        .foregroundStyle(.secondary)
        .frame(height: 14)
        .padding(.trailing, Self.trailing)
        .accessibilityHidden(true)
        .task(id: reduceMotion) { await draw() }
    }

    /// In decibels, as one hears: speech from a simulator peaks near -14 dB and quiet sound near -30.
    private static func height(_ level: Double) -> Double {
        guard level > 0 else { return 0 }
        return min(1, max(0, (20 * log10(level) + 50) / 44))
    }

    /// Moves the level the topic last pushed one bar along at each step.
    private func draw() async {
        while !Task.isCancelled {
            let level = sound.level ?? 0
            let next = reduceMotion ? (level > 0 ? Self.still : Self.still.map { _ in 0 }) : heights.dropFirst() + [Self.height(level)]
            if next != heights {
                withAnimation(reduceMotion ? nil : .linear(duration: 0.1)) { heights = next }
            }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return // The pill left the screen.
            }
        }
    }
}
