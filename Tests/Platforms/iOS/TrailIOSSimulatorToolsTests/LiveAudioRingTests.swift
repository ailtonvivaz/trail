import Foundation
import Testing
@testable import TrailIOSSimulatorTools

@Suite("Live audio ring", .timeLimit(.minutes(1)))
struct LiveAudioRingTests {
    private func pcm(_ samples: [Int16]) -> Data {
        samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func take(_ ring: LiveAudioRing, frames: Int, channels: Int = 1) -> [Float] {
        var out = [Float](repeating: .nan, count: frames * channels)
        out.withUnsafeMutableBufferPointer { ring.take(into: $0.baseAddress!, frames: frames, channels: channels) }
        return out
    }

    @Test("Audio comes out in order, on every channel, then silence when none has arrived")
    func order() {
        let ring = LiveAudioRing()
        ring.write(pcm([16_384, -16_384, 8_192]))
        #expect(take(ring, frames: 2, channels: 2) == [0.5, 0.5, -0.5, -0.5])
        #expect(take(ring, frames: 3) == [0.25, 0, 0])
    }

    @Test("Audio that builds up past the lag is skipped, so the app hears the Mac with little delay")
    func lag() {
        let ring = LiveAudioRing()
        let count = LiveAudioRing.maximumLag + 100
        ring.write(pcm((0..<count).map { Int16(truncatingIfNeeded: $0 + 1) }))
        let out = take(ring, frames: LiveAudioRing.capacity)
        #expect(out.filter { $0 != 0 }.count == LiveAudioRing.maximumLag / 2)
        #expect(out[0] == Float(count - LiveAudioRing.maximumLag / 2 + 1) / 32_768, "The newest audio is kept.")
    }

    @Test("A writer ahead of a stalled reader drops what does not fit")
    func overflow() {
        let ring = LiveAudioRing()
        ring.write(pcm([Int16](repeating: 1, count: LiveAudioRing.capacity)))
        ring.write(pcm([Int16](repeating: 2, count: 10)))
        ring.reset()
        #expect(take(ring, frames: 4) == [0, 0, 0, 0])
    }
}
