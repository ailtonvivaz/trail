import SwiftUI

/// Sacudir: the device wobbles like a phone shaken in the hand, on every bump of `trigger`. Same
/// beats as the Studio mirror (`mirrorShake`: ±6pt, ±1.4°, damped), each swing smaller than the
/// last and a spring into rest instead of a hard stop.
public struct ShakeEffect: ViewModifier {
    let trigger: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(trigger: Int) {
        self.trigger = trigger
    }

    private struct Pose {
        var x: CGFloat = 0
        var roll: Double = 0
    }

    private static let beats: [(x: CGFloat, roll: Double)] = [(-7, -1.6), (7, 1.6), (-5, -1.1), (4, 0.7), (-2, -0.3)]
    private static let beat = 0.06

    public func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content.keyframeAnimator(initialValue: Pose(), trigger: trigger) { view, pose in
                view
                    .rotationEffect(.degrees(pose.roll))
                    .offset(x: pose.x)
            } keyframes: { _ in
                KeyframeTrack(\.x) {
                    for beat in Self.beats { CubicKeyframe(beat.x, duration: Self.beat) }
                    SpringKeyframe(0, duration: Self.beat * 3, spring: .bouncy)
                }
                KeyframeTrack(\.roll) {
                    for beat in Self.beats { CubicKeyframe(beat.roll, duration: Self.beat) }
                    SpringKeyframe(0, duration: Self.beat * 3, spring: .bouncy)
                }
            }
        }
    }
}
