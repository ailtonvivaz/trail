import CoreAudio
import Foundation
import Synchronization
import TrailLogging
import TrailMicrophoneAudio
import TrailRuntime
import TrailTools

/// Plays audio into Trail Microphone's feed, an output-only device: the driver returns what it gets
/// on the Trail Microphone input, which is what a simulator routed to it records. The feed has no
/// input, so playing never counts as using a microphone; any input stream a device has is still
/// turned off for this IO.
///
/// The audio is either prepared (a file or speech, from its start at each recording) or the Mac's
/// microphone, opened at each start and closed at each stop, so the Mac's input is open only while
/// the app records.
final class TrailMicrophonePlayback: Sendable {
    private static let logger = TrailLogger(.ios, "microphone.playback")

    private struct Running {
        let device: AudioDeviceID
        let proc: AudioDeviceIOProcID
    }

    /// Resolved on every start: Core Audio assigns a new ID when it restarts.
    private let device: @Sendable () -> AudioDeviceID?
    /// Mono samples at the driver's rate.
    private let samples: [Float]
    private let loop: Bool
    /// The Mac's microphone and what to do if it stops on its own; nil for prepared audio.
    private let host: (microphone: HostMicrophone, input: String?, onEvent: @Sendable (MicrophoneProviderEvent) -> Void)?
    private let live = LiveAudioRing()
    private let frames = Atomic<Int>(0)
    private let proc = Mutex<Running?>(nil)
    private let capture = Mutex<(any HostMicrophoneRecording)?>(nil)

    /// `pcm` is headerless mono signed 16-bit at 48 kHz, as `MicrophoneAudio` prepares it.
    init(device: @escaping @Sendable () -> AudioDeviceID?, pcm: Data, loop: Bool) {
        self.device = device
        self.loop = loop
        host = nil
        samples = pcm.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32_768 }
        }
    }

    /// Plays the Mac's microphone live. `onFailure` runs once if the capture stops on its own.
    /// `input` is the Mac's input to play; nil follows its default input. `onEvent` gets its level
    /// and `failed` if the capture stops on its own.
    init(
        device: @escaping @Sendable () -> AudioDeviceID?, host: HostMicrophone, input: String?,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) {
        self.device = device
        loop = false
        samples = []
        self.host = (host, input, onEvent)
    }

    /// Seconds of audio delivered so far, without the silence after a file that does not loop.
    var duration: Double {
        let played = frames.load(ordering: .relaxed)
        let delivered = loop || host != nil || samples.isEmpty ? played : min(played, samples.count)
        return Double(delivered) / Double(MicrophoneAudio.sampleRate)
    }

    /// Starts from the beginning of the audio.
    func start() throws {
        try proc.withLock { current in
            guard current == nil else { return }
            guard let device = device() else { throw Self.failure(kAudioHardwareBadDeviceError) }
            frames.store(0, ordering: .relaxed)
            // Open the Mac's input first: what it captures from here on is the recording's.
            try openHost()
            var created: AudioDeviceIOProcID?
            // The block keeps this object alive until stop() destroys it.
            let status = AudioDeviceCreateIOProcIDWithBlock(&created, device, nil) { [self] _, _, _, output, _ in
                render(into: output)
            }
            guard status == noErr, let created else {
                closeHost()
                throw Self.failure(status)
            }
            let disabled = Self.disableInput(device: device, proc: created)
            let started = disabled == noErr ? AudioDeviceStart(device, created) : disabled
            guard started == noErr else {
                AudioDeviceDestroyIOProcID(device, created)
                closeHost()
                throw Self.failure(started)
            }
            current = Running(device: device, proc: created)
        }
    }

    private func openHost() throws {
        guard let host else { return }
        live.reset()
        let onEvent = host.onEvent
        let meter = MicrophoneLevelMeter { onEvent(.level($0)) }
        let recording = try host.microphone.capture(host.input, { onEvent(.failed) }) { [live] pcm in
            live.write(pcm)
            meter.feed(pcm)
        }
        capture.withLock { $0 = recording }
    }

    private func closeHost() {
        capture.withLock { current in
            current?.stop()
            current = nil
        }
    }

    /// Stops sending audio and closes the Mac's input. Safe to call more than once.
    func stop() {
        defer { closeHost() }
        proc.withLock { current in
            guard let running = current else { return }
            current = nil
            let stopped = AudioDeviceStop(running.device, running.proc)
            let destroyed = AudioDeviceDestroyIOProcID(running.device, running.proc)
            if stopped != noErr || destroyed != noErr {
                Self.logger.debug(
                    "Could not stop Trail Microphone playback",
                    ["stop": .public(Int(stopped)), "destroy": .public(Int(destroyed))]
                )
            }
        }
    }

    /// Turns off every input stream for this IO proc, so starting it reads no input.
    private static func disableInput(device: AudioDeviceID, proc: AudioDeviceIOProcID) -> OSStatus {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var inputStreams = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        // The feed has no input stream: nothing to turn off.
        guard AudioObjectGetPropertyDataSize(device, &inputStreams, 0, nil, &size) == noErr, size > 0 else { return noErr }
        var status = AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size)
        guard status == noErr else { return status }
        let header = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn) ?? 0
        guard Int(size) >= header else { return kAudioHardwareBadPropertySizeError }
        let buffer = UnsafeMutableRawPointer.allocate(
            byteCount: max(Int(size), MemoryLayout<AudioHardwareIOProcStreamUsage>.size),
            alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment
        )
        defer { buffer.deallocate() }
        let usage = buffer.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.pointee.mIOProc = unsafeBitCast(proc, to: UnsafeMutableRawPointer.self)
        status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, buffer)
        guard status == noErr else { return status }
        let streams = Int(usage.pointee.mNumberStreams)
        guard header + streams * MemoryLayout<UInt32>.stride <= Int(size) else { return kAudioHardwareBadPropertySizeError }
        let flags = (buffer + header).bindMemory(to: UInt32.self, capacity: streams)
        for index in 0..<streams { flags[index] = 0 }
        return AudioObjectSetPropertyData(device, &address, 0, nil, size, buffer)
    }

    /// Runs on Core Audio's real-time thread: no locks and no allocation.
    private func render(into output: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(output)
        if host != nil {
            var written = 0
            for (index, buffer) in buffers.enumerated() {
                guard let data = buffer.mData else { continue }
                let channels = Int(max(buffer.mNumberChannels, 1))
                let count = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
                let out = data.assumingMemoryBound(to: Float.self)
                // One read per callback: every buffer gets the same frames.
                if index == 0 {
                    live.take(into: out, frames: count, channels: channels)
                } else if let first = buffers[0].mData {
                    let source = first.assumingMemoryBound(to: Float.self)
                    let firstChannels = Int(max(buffers[0].mNumberChannels, 1))
                    for frame in 0..<count {
                        for channel in 0..<channels { out[frame * channels + channel] = source[frame * firstChannels] }
                    }
                }
                written = max(written, count)
            }
            frames.store(frames.load(ordering: .relaxed) + written, ordering: .relaxed)
            return
        }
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

/// The Mac's microphone on its way to Trail Microphone: one writer (the capture queue) and one
/// reader (Core Audio's real-time thread), with no locks and no allocation on the reader's side.
/// The reader skips ahead when audio builds up, so the app hears the Mac with little delay; the
/// writer drops what does not fit when the reader stalls.
final class LiveAudioRing: @unchecked Sendable {
    /// About a third of a second at 48 kHz; a power of two.
    static let capacity = 16_384
    /// The most audio the reader lets wait, about 60 ms; it skips to half of it beyond that.
    static let maximumLag = 2_880

    // Written only by `write` and read only by `take`, ordered by `written` and `consumed`.
    private let storage = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let written = Atomic<Int>(0)
    private let consumed = Atomic<Int>(0)

    deinit { storage.deallocate() }

    /// Empties the ring. Only while neither side runs.
    func reset() {
        written.store(0, ordering: .releasing)
        consumed.store(0, ordering: .releasing)
    }

    /// Headerless mono signed 16-bit little-endian PCM.
    func write(_ pcm: Data) {
        let start = written.load(ordering: .relaxed)
        let free = Self.capacity - (start - consumed.load(ordering: .acquiring))
        let count = min(pcm.count / 2, free)
        guard count > 0 else { return }
        pcm.withUnsafeBytes { raw in
            for index in 0..<count {
                let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
                storage[(start + index) & (Self.capacity - 1)] = Float(sample) / 32_768
            }
        }
        written.store(start + count, ordering: .releasing)
    }

    /// Fills `frames` interleaved frames, silence where no audio has arrived.
    func take(into out: UnsafeMutablePointer<Float>, frames: Int, channels: Int) {
        let end = written.load(ordering: .acquiring)
        var start = consumed.load(ordering: .relaxed)
        if end - start > Self.maximumLag { start = end - Self.maximumLag / 2 }
        let available = min(frames, end - start)
        for frame in 0..<frames {
            let value = frame < available ? storage[(start + frame) & (Self.capacity - 1)] : 0
            for channel in 0..<channels { out[frame * channels + channel] = value }
        }
        consumed.store(start + available, ordering: .releasing)
    }
}
