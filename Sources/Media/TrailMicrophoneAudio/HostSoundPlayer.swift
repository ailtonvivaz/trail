import AudioToolbox
import Foundation
import TrailLogging

/// Plays live 48 kHz stereo signed 16-bit PCM on one of the Mac's outputs. Sound that arrives faster than
/// it plays is dropped, so what is heard stays close to the device. The Mac's output is open only while
/// there is something to play.
public final class HostSoundPlayer: @unchecked Sendable {
    private static let logger = TrailLogger(.media, "sound-output")
    private static let bytesPerSecond = 48_000 * 4
    /// Waits for this much before it starts, so the first late packet is not a gap.
    static let lead = 0.04
    /// The most sound that may wait.
    static let maximumLag = 0.12

    private struct State {
        var queue: AudioQueueRef?
        /// Bytes handed to the Mac and not played yet.
        var waiting = 0
        var running = false
        var failed = false
        var idle: DispatchWorkItem?
    }

    private let output: String?
    /// Only read and changed on `work`, where the Mac reports played buffers too.
    private var state = State()
    private let work = DispatchQueue(label: "trail.sound-output.player")

    /// `output` is a Core Audio device UID; nil follows the Mac's current output.
    public init(output: String?) {
        self.output = output
    }

    public func play(_ pcm: Data) {
        work.async { [self] in enqueue(pcm) }
    }

    /// Releases the Mac's output. Nothing plays after it returns.
    public func stop() {
        work.sync {
            state.idle?.cancel()
            state.failed = true
            close()
        }
    }

    // On `work`.
    private func enqueue(_ pcm: Data) {
        guard !pcm.isEmpty, let queue = openQueue() else { return }
        guard Double(state.waiting) / Double(Self.bytesPerSecond) < Self.maximumLag else { return }
        var buffer: AudioQueueBufferRef?
        guard AudioQueueAllocateBuffer(queue, UInt32(pcm.count), &buffer) == noErr, let buffer else { return }
        pcm.copyBytes(to: buffer.pointee.mAudioData.assumingMemoryBound(to: UInt8.self), count: pcm.count)
        buffer.pointee.mAudioDataByteSize = UInt32(pcm.count)
        let status = AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        guard status == noErr else {
            AudioQueueFreeBuffer(queue, buffer)
            return Self.logger.debug("Could not play a device's sound", ["status": .public(Int(status))])
        }
        state.waiting += pcm.count
        if !state.running, Double(state.waiting) / Double(Self.bytesPerSecond) >= Self.lead {
            state.running = true
            let started = AudioQueueStart(queue, nil)
            if started != noErr { fail(started) }
        }
        pauseWhenIdle()
    }

    /// Two seconds without sound from the device closes the Mac's output until it plays again.
    private func pauseWhenIdle() {
        let item = DispatchWorkItem { [weak self] in self?.close() }
        state.idle?.cancel()
        state.idle = item
        work.asyncAfter(deadline: .now() + 2, execute: item)
    }

    private func close() {
        if let queue = state.queue { AudioQueueDispose(queue, true) }
        state.queue = nil
        state.running = false
        state.waiting = 0
    }

    private func openQueue() -> AudioQueueRef? {
        if let queue = state.queue { return queue }
        guard !state.failed else { return nil }
        var format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0
        )
        var queue: AudioQueueRef?
        // The block frees each buffer once it was played.
        let status = AudioQueueNewOutputWithDispatchQueue(&queue, &format, 0, work) { [weak self] queue, buffer in
            let played = Int(buffer.pointee.mAudioDataByteSize)
            AudioQueueFreeBuffer(queue, buffer)
            guard let self else { return }
            state.waiting = max(0, state.waiting - played)
        }
        guard status == noErr, let queue else {
            fail(status)
            return nil
        }
        if var uid = output as CFString? {
            let chosen = withUnsafePointer(to: &uid) {
                AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, $0, UInt32(MemoryLayout<CFString>.size))
            }
            guard chosen == noErr else {
                AudioQueueDispose(queue, true)
                fail(chosen)
                return nil
            }
        }
        state.queue = queue
        return queue
    }

    private func fail(_ status: OSStatus) {
        state.failed = true
        Self.logger.error("Could not open the Mac's output for a device's sound", ["status": .public(Int(status))])
    }
}
