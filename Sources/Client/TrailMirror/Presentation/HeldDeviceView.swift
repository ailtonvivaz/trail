import SwiftUI

/// The device as it is held, as Device Hub shows it: the shell, drawn for the interface's
/// rotation, is turned back to the device's own portrait and then to the physical orientation,
/// shell and screen together. A turn the interface refused (a portrait-only app, upside down on
/// an iPhone) shows the device turned with the app on its side, as on a real device. A turn
/// animates; a new shell for the same hold swaps in place.
public struct HeldDeviceView<Content: View>: View {
    /// Clockwise quarter turns the shell artwork is drawn at (the interface's rotation).
    let shellTurns: Int
    /// Clockwise quarter turns of the device on screen; nil shows the shell as drawn.
    let heldTurns: Int?
    /// The device's own upright size, held while a window of its own turns with it: it keeps its
    /// size and only turns. Nil: its frame moves from the slot as laid out before the turn to after,
    /// in the turn's animation.
    let upright: CGSize?
    @ViewBuilder let content: () -> Content

    public init(
        shellTurns: Int,
        heldTurns: Int?,
        upright: CGSize? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.shellTurns = shellTurns
        self.heldTurns = heldTurns
        self.upright = upright
        self.content = content
    }

    /// The device's turn on screen in degrees, kept running so a turn goes the short way, and
    /// the quarter turn it is laid out for; both move in the same animation.
    @State private var angle: Double?
    @State private var shown: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var target: Int { heldTurns ?? shellTurns }

    /// The quarter turn shown and whether the hold behind it is known: the first known hold (a
    /// device opened turned) shows at once, only a turn from a known hold animates.
    private struct Hold: Equatable {
        var turns: Int
        var known: Bool
    }

    public var body: some View {
        GeometryReader { proxy in
            let native = upright ?? ((shown ?? target).isMultiple(of: 2) ? proxy.size : Self.swapped(proxy.size))
            let shell = shellTurns.isMultiple(of: 2) ? native : Self.swapped(native)
            let turn = angle ?? Double(target) * 90
            content()
                // What the device is turned by on screen, net of the shell's own drawing turn: a
                // glyph inside (a hardware button's icon) turns back by it to stay upright.
                .environment(\.heldDeviceTurnDegrees, turn - Double(shellTurns) * 90)
                .frame(width: shell.width, height: shell.height)
                // A turned view takes the pointer only inside its own frame: the room around it
                // keeps the button icons outside the shell hoverable and clickable at every turn.
                .padding(Self.buttonRoom)
                .rotationEffect(.degrees(Double(-shellTurns) * 90))
                .padding(-Self.buttonRoom)
                // A new shell for the same hold replaces the old one where it stands.
                .transaction(value: shellTurns) { $0.animation = nil }
                .frame(width: native.width, height: native.height)
                .padding(Self.buttonRoom)
                .rotationEffect(.degrees(turn))
                .padding(-Self.buttonRoom)
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .onChange(of: Hold(turns: target, known: heldTurns != nil), initial: true) { old, hold in
            let new = hold.turns
            guard let angle, old.known, old.turns != new else {
                self.angle = Double(new) * 90
                shown = new
                return
            }
            // The short way; a half turn goes clockwise.
            let delta = (new - old.turns + 4) % 4 == 3 ? -1 : (new - old.turns + 4) % 4
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.45)) {
                self.angle = angle + Double(delta) * 90
                shown = new
            }
        }
    }

    private static var buttonRoom: CGFloat { HardwareButtonControlMetrics.buttonRoom }

    private static func swapped(_ size: CGSize) -> CGSize {
        CGSize(width: size.height, height: size.width)
    }
}

extension EnvironmentValues {
    /// Degrees clockwise the held device is turned on screen relative to its shell artwork
    /// (`HeldDeviceView`); 0 outside one.
    @Entry public var heldDeviceTurnDegrees: Double = 0
}
