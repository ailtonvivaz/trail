import CoreAudio
import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// Plays prepared audio into Trail Microphone's output. The driver returns its output on its
/// input, which is what a simulator routed to Trail Microphone records. Writing to an output
/// device never opens a microphone, so this needs no microphone access on the Mac.
final class TrailMicrophonePlayback: Sendable {
    private static let logger = TrailLogger(.ios, "microphone.playback")

    private let device: AudioDeviceID
    /// Mono samples at the driver's rate.
    private let samples: [Float]
    private let loop: Bool
    private let frames = Atomic<Int>(0)
    private let proc = Mutex<AudioDeviceIOProcID?>(nil)

    /// `pcm` is headerless mono signed 16-bit at 48 kHz, as `MicrophoneAudio` prepares it.
    init(device: AudioDeviceID, pcm: Data, loop: Bool) {
        self.device = device
        self.loop = loop
        samples = pcm.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32_768 }
        }
    }

    /// Seconds of audio delivered so far, without the silence after a file that does not loop.
    var duration: Double {
        let played = frames.load(ordering: .relaxed)
        let delivered = loop || samples.isEmpty ? played : min(played, samples.count)
        return Double(delivered) / Double(MicrophoneAudio.sampleRate)
    }

    /// Starts from the beginning of the audio.
    func start() throws {
        try proc.withLock { current in
            guard current == nil else { return }
            frames.store(0, ordering: .relaxed)
            var created: AudioDeviceIOProcID?
            // The block keeps this object alive until stop() destroys it.
            let status = AudioDeviceCreateIOProcIDWithBlock(&created, device, nil) { [self] _, _, _, output, _ in
                render(into: output)
            }
            guard status == noErr, let created else { throw Self.failure(status) }
            let started = AudioDeviceStart(device, created)
            guard started == noErr else {
                AudioDeviceDestroyIOProcID(device, created)
                throw Self.failure(started)
            }
            current = created
        }
    }

    /// Stops sending audio. Safe to call more than once.
    func stop() {
        proc.withLock { current in
            guard let id = current else { return }
            current = nil
            let stopped = AudioDeviceStop(device, id)
            let destroyed = AudioDeviceDestroyIOProcID(device, id)
            if stopped != noErr || destroyed != noErr {
                Self.logger.debug(
                    "Could not stop Trail Microphone playback",
                    ["stop": .public(Int(stopped)), "destroy": .public(Int(destroyed))]
                )
            }
        }
    }

    /// Runs on Core Audio's real-time thread: no locks and no allocation.
    private func render(into output: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(output)
        var position = frames.load(ordering: .relaxed)
        var written = 0
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let channels = Int(max(buffer.mNumberChannels, 1))
            let count = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            let out = data.assumingMemoryBound(to: Float.self)
            for frame in 0..<count {
                var index = position + frame
                if loop, !samples.isEmpty { index %= samples.count }
                let value = index < samples.count ? samples[index] : 0
                for channel in 0..<channels { out[frame * channels + channel] = value }
            }
            written = max(written, count)
        }
        position += written
        frames.store(position, ordering: .relaxed)
    }

    private static func failure(_ status: OSStatus) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "Trail Microphone could not play the audio. Check it with trail microphone driver.",
            retryable: true,
            details: [.init(key: "status", value: String(status))]
        )
    }
}
