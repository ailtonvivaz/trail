import Foundation
import Synchronization

/// The level of the Mac's microphone as a device hears it: fed headerless mono signed 16-bit PCM at
/// 48 kHz in capture order, it gives one reading in 0...1 every tenth of a second (the RMS from
/// -60 dBFS, silence, to 0 dBFS), so the level a client shows moves with the voice without flooding it.
public final class MicrophoneLevelMeter: Sendable {
    /// A tenth of a second at 48 kHz.
    static let window = 4_800
    private static let floor = -60.0

    private struct Window {
        var sum = 0.0
        var count = 0
    }

    private let current = Mutex(Window())
    private let onLevel: @Sendable (Double) -> Void

    public init(onLevel: @escaping @Sendable (Double) -> Void) {
        self.onLevel = onLevel
    }

    public func feed(_ pcm: Data) {
        var readings: [Double] = []
        current.withLock { window in
            pcm.withUnsafeBytes { raw in
                for index in 0 ..< raw.count / 2 {
                    let sample = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32_768
                    window.sum += sample * sample
                    window.count += 1
                    if window.count == Self.window {
                        readings.append(Self.level(rms: (window.sum / Double(window.count)).squareRoot()))
                        window = Window()
                    }
                }
            }
        }
        readings.forEach(onLevel)
    }

    static func level(rms: Double) -> Double {
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(1, max(0, (decibels - floor) / -floor))
    }
}
