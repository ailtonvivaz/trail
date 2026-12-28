import CoreVideo
import SwiftUI
import TrailMedia
import TrailMirror
import TrailClient

/// Samples only the region reserved for the clock. A drawing already there
/// belongs to the app, including status text rendered by the app itself.
@MainActor
@Observable
final class InstanceClock {
    enum Ink { case light, dark }
    private(set) var ink: Ink?
    @ObservationIgnored private var picture: CVPixelBuffer?

    func present(_ frame: CVPixelBuffer?, bar: AppInstance.StatusBar?) {
        picture = frame
        refresh(bar)
    }

    func refresh(_ bar: AppInstance.StatusBar?) {
        let next = bar.flatMap { bar in picture.flatMap { Self.ink(for: bar, in: $0) } }
        if ink != next { ink = next }
    }

    static func center(_ bar: AppInstance.StatusBar) -> CGPoint {
        let width = CGFloat(bar.screenWidth)
        let x = bar.tablet ? 56 : (bar.height <= 24 ? width / 2 : width * 0.25 - 19.5)
        return CGPoint(x: x, y: CGFloat(bar.height) / 2)
    }

    static func fontSize(_ bar: AppInstance.StatusBar) -> CGFloat {
        bar.tablet ? 14 : (bar.height <= 24 ? 13 : 17)
    }

    static func ink(for bar: AppInstance.StatusBar, in frame: CVPixelBuffer) -> Ink? {
        let width = CVPixelBufferGetWidth(frame)
        let height = CVPixelBufferGetHeight(frame)
        guard width > 0, height > 0,
              CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA,
              abs(Double(width * bar.screenHeight) / Double(height * bar.screenWidth) - 1) < 0.01,
              CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(frame)
        let scale = CGFloat(width) / CGFloat(bar.screenWidth)
        let point = center(bar)
        let x1 = max(0, Int((point.x - 29) * scale))
        let x2 = min(width, Int((point.x + 29) * scale))
        let y1 = max(0, Int((point.y - 10) * scale))
        let y2 = min(height, Int(min(CGFloat(bar.height), point.y + 10) * scale))
        guard x1 < x2, y1 < y2 else { return nil }
        var low = 255, high = 0
        let step = max(1, Int(scale))
        for y in Swift.stride(from: y1, to: y2, by: step) {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in Swift.stride(from: x1, to: x2, by: step) {
                let p = row.advanced(by: x * 4)
                let brightness = (54 * Int(p[2]) + 183 * Int(p[1]) + 19 * Int(p[0])) >> 8
                low = min(low, brightness)
                high = max(high, brightness)
                guard high - low < 42 else { return nil }
            }
        }
        switch bar.style {
        case .light: return .light
        case .dark: return .dark
        case .automatic: return high + low < 270 ? .light : .dark
        }
    }
}

struct InstanceClockOverlay: View {
    let bar: AppInstance.StatusBar
    let ink: InstanceClock.Ink
    let rect: CGRect
    /// How the picture is turned inside the device: the clock turns with it.
    let rotation: ScreenContentRotation

    var body: some View {
        let size = rotation.swapsAxes ? CGSize(width: rect.height, height: rect.width) : rect.size
        clock(in: CGRect(origin: .zero, size: size))
            .frame(width: size.width, height: size.height)
            .rotationEffect(.degrees(Double(rotation.rawValue) * 90))
            .position(x: rect.midX, y: rect.midY)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func clock(in rect: CGRect) -> some View {
        let scale = rect.width / CGFloat(bar.screenWidth)
        let center = InstanceClock.center(bar)
        if scale > 0, abs(scale * CGFloat(bar.screenHeight) - rect.height) < max(2, rect.height * 0.01) {
            Text(verbatim: bar.time)
                .font(.system(size: InstanceClock.fontSize(bar) * scale, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(ink == .light ? Color.white : Color.black)
                .fixedSize()
                .position(x: rect.minX + center.x * scale, y: rect.minY + center.y * scale)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
