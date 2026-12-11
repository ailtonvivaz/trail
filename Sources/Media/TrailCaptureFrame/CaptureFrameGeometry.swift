import Foundation

/// How the device was held from `t` (nanoseconds from the video's start): clockwise quarter turns
/// on screen, the mirror's `heldQuarterTurns`.
public struct CaptureHold: Sendable, Hashable {
    public let t: UInt64
    public let turns: Int

    public init(t: UInt64, turns: Int) {
        self.t = t
        self.turns = turns
    }

    /// The device held portrait, landscapeRight, upside down or landscapeLeft, as the mirror turns
    /// it; flat or unknown keeps the last hold.
    public static func turns(_ orientation: String) -> Int? {
        switch orientation {
        case "portrait": 0
        case "landscapeRight": 1
        case "portraitUpsideDown": 2
        case "landscapeLeft": 3
        default: nil
        }
    }

    /// The device's angle on screen at `t`, in degrees: a change of hold turns the short way over
    /// `turnSeconds` with the mirror's easing, as `HeldDeviceView` does live.
    public static func angle(_ holds: [CaptureHold], at t: UInt64, turnSeconds: Double = 0.45) -> Double {
        guard let first = holds.first else { return 0 }
        var angle = Double(first.turns) * 90
        var previous = first.turns
        for hold in holds.dropFirst() {
            guard hold.t <= t else { break }
            let delta = (hold.turns - previous + 4) % 4 == 3 ? -1 : (hold.turns - previous + 4) % 4
            let start = angle
            let end = angle + Double(delta) * 90
            let progress = min(1, Double(t - hold.t) / 1_000_000_000 / turnSeconds)
            angle = start + (end - start) * smooth(progress)
            if progress < 1 { return angle }
            angle = end
            previous = hold.turns
        }
        return angle
    }

    /// Ease in and out, close to SwiftUI's `.smooth`.
    private static func smooth(_ x: Double) -> Double {
        x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }
}

/// The measures of a framed Capture every host draws with (CoreImage on the Mac, cairo on Linux): the
/// shell brought back to the panel's portrait, the canvas, and where the device sits in it.
public enum CaptureFrameGeometry {
    /// Long side cap: a 4K-class file is plenty for a phone, and H.264 stops at 4096.
    public static let maximumLongSide = 2_880.0

    /// A point as the interface draws it (upright, 0...1) in the panel's native buffer: the hub
    /// turned the buffer `turns` clockwise to stand it up, so this turns back.
    public static func native(x: Double, y: Double, undoing turns: Int) -> CGPoint {
        var point = CGPoint(x: x, y: y)
        for _ in 0 ..< (((turns % 4) + 4) % 4) {
            // Counterclockwise quarter turn of the unit square.
            point = CGPoint(x: point.y, y: 1 - point.x)
        }
        return point
    }

    /// A framed export's average bit rate: three bits a pixel, at least 4 Mbit/s.
    public static func exportBitRate(canvas: CGSize) -> Int {
        max(4_000_000, Int(canvas.width * canvas.height) * 3)
    }

    /// The shell drawn `turns` clockwise quarter turns from its portrait, brought back to it.
    public static func native(size: CGSize, rect: CGRect, undoing turns: Int) -> (CGSize, CGRect) {
        var size = size
        var rect = rect
        // Each clockwise quarter turn maps (x, y) in W×H to (H - y, x) in H×W.
        for _ in 0 ..< ((4 - turns % 4) % 4) {
            rect = CGRect(x: size.height - rect.maxY, y: rect.minX, width: rect.height, height: rect.width)
            size = CGSize(width: size.height, height: size.width)
        }
        return (size, rect)
    }

    /// The device's box (`deviceSize`, its portrait) in the hold it was in for longest, plus the
    /// padding, stretched to the chosen proportion; capped, even sides.
    public static func canvasSize(
        deviceSize: CGSize,
        holds: [CaptureHold],
        style: CaptureStyle,
        durationNanoseconds duration: UInt64
    ) -> CGSize {
        var sideways: UInt64 = 0
        for (index, hold) in holds.enumerated() where hold.turns % 2 == 1 {
            let end = index + 1 < holds.count ? holds[index + 1].t : duration
            sideways += end > hold.t ? end - hold.t : 0
        }
        let box = sideways * 2 > duration
            ? CGSize(width: deviceSize.height, height: deviceSize.width)
            : deviceSize
        var padded = CGSize(
            width: box.width / (1 - 2 * style.padding),
            height: box.height / (1 - 2 * style.padding)
        )
        let ratio = style.aspect.ratio
        padded = padded.width / padded.height < ratio
            ? CGSize(width: padded.height * ratio, height: padded.height)
            : CGSize(width: padded.width, height: padded.width / ratio)
        let cap = min(1, maximumLongSide / max(padded.width, padded.height))
        return CGSize(
            width: (padded.width * cap / 2).rounded() * 2,
            height: (padded.height * cap / 2).rounded() * 2
        )
    }

    /// The scale that fits the device (`deviceSize`), turned `angle` radians, inside the canvas less
    /// its padding. The device is drawn about its center, at the canvas's center.
    public static func fit(deviceSize: CGSize, angle: Double, canvas: CGSize, padding: Double) -> Double {
        let inner = CGSize(width: canvas.width * (1 - 2 * padding), height: canvas.height * (1 - 2 * padding))
        let box = CGSize(
            width: abs(deviceSize.width * cos(angle)) + abs(deviceSize.height * sin(angle)),
            height: abs(deviceSize.width * sin(angle)) + abs(deviceSize.height * cos(angle))
        )
        return min(inner.width / box.width, inner.height / box.height)
    }

    /// A drawn device (transparent around it, `deviceSize` pixels) centered on the style's canvas, in
    /// its proportion, with its room on each side: the canvas and the device's rect in it.
    public static func placed(deviceSize: CGSize, style: CaptureStyle) -> (canvas: CGSize, device: CGRect) {
        var canvas = CGSize(
            width: deviceSize.width / (1 - 2 * style.padding),
            height: deviceSize.height / (1 - 2 * style.padding)
        )
        let ratio = style.aspect.ratio
        canvas = canvas.width / canvas.height < ratio
            ? CGSize(width: canvas.height * ratio, height: canvas.height)
            : CGSize(width: canvas.width, height: canvas.width / ratio)
        let cap = min(1, maximumLongSide / max(canvas.width, canvas.height))
        let size = CGSize(width: (canvas.width * cap).rounded(), height: (canvas.height * cap).rounded())
        let drawn = CGSize(width: deviceSize.width * cap, height: deviceSize.height * cap)
        return (size, CGRect(
            x: (size.width - drawn.width) / 2,
            y: (size.height - drawn.height) / 2,
            width: drawn.width,
            height: drawn.height
        ))
    }
}
