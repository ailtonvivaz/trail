#if canImport(AVFoundation)
import Foundation
import Synchronization
import TrailAndroidEmulatorControl
import TrailAndroidShared
import TrailRuntime
import TrailScreenRecording

/// The sound of one Emulator recording: the Emulator's own gRPC `streamAudio` (48 kHz stereo signed 16-bit PCM,
/// `MODE_REAL_TIME`), over the Session's single Emulator connection. It carries the device volume, so the file
/// holds what the person hears, and the guest keeps playing. No second server and no Android version limit
/// (measured: 685 packets for 8.01 s of audio in 8.01 s of clock, continuous stamps).
///
/// Timestamps: `AudioPacket.timestamp` is microseconds on the Emulator's clock. The first packet is anchored to
/// the host clock once and later packets are placed by the stamp's distance from the first
/// (`ScreenAudioDeviceClockAnchor`, the scheme the scrcpy source uses), after `AndroidEmulatorAudioStamps`
/// takes their jitter out.
///
/// Lifecycle: `begin()` opens the stream at once so it overlaps the video's wait for its first keyframe; packets
/// that arrive before `attach(_:)` are dropped. The Emulator can stay quiet until the guest starts playing, so
/// the source stays open until the video ends. The sink tracks whether it received samples, since the video
/// can finish before the stream stops. `stop()` ends the stream and is idempotent; the
/// recorder calls it from its `onDetach`.
final class AndroidEmulatorAudioSource: Sendable {
    private static let sampleRate = 48_000
    private static let channels = 2
    private static let bytesPerFrame = 4
    private struct State {
        var task: Task<Void, Never>?
        var sink: ScreenAudioWriter?
        var failed = false
        var stopped = false
    }

    private let serial: String
    private let packets: @Sendable () throws -> AsyncThrowingStream<AndroidEmulatorAudioPacket, any Error>
    private let hostNow: @Sendable () -> UInt64
    private let state = Mutex(State())

    init(
        serial: String,
        hostNow: @escaping @Sendable () -> UInt64 = ScreenAudioHostTime.now,
        packets: @escaping @Sendable () throws -> AsyncThrowingStream<AndroidEmulatorAudioPacket, any Error>
    ) {
        self.serial = serial
        self.hostNow = hostNow
        self.packets = packets
    }

    /// Opens the stream in the background. Idempotent.
    func begin() {
        state.withLock { state in
            guard state.task == nil, !state.stopped else { return }
            state.task = Task { [self] in await run() }
        }
    }

    /// Hands over the recording's sound file. A source that already failed or stopped abandons it at once.
    func attach(_ sink: ScreenAudioWriter) {
        sink.expectPCM()
        let alreadyFailed = state.withLock { state -> Bool in
            state.sink = sink
            return state.failed || state.stopped
        }
        if alreadyFailed { sink.markInterrupted() }
    }

    /// Ends the stream (cancelling the iteration cancels the gRPC call) and waits for the read to finish.
    func stop() async {
        let task = state.withLock { state in
            state.stopped = true
            return state.task
        }
        task?.cancel()
        await task?.value
    }

    private func run() async {
        var clockAnchor = ScreenAudioDeviceClockAnchor()
        var stamps = AndroidEmulatorAudioStamps(sampleRate: Self.sampleRate)
        do {
            for try await packet in try packets() {
                try Task.checkCancellation()
                let arrived = hostNow()
                let usable = packet.pcm.count - packet.pcm.count % Self.bytesPerFrame
                guard usable > 0 else { continue }
                let sink = state.withLock { state -> ScreenAudioWriter? in
                    guard !state.failed, !state.stopped else { return nil }
                    return state.sink
                }
                let frames = usable / Self.bytesPerFrame
                let blockNanoseconds = UInt64(frames) * 1_000_000_000 / UInt64(Self.sampleRate)
                let host = clockAnchor.hostNanoseconds(
                    deviceMicroseconds: stamps.steady(packet.timestampMicroseconds, frames: frames),
                    arrivedHostNanoseconds: arrived,
                    blockNanoseconds: blockNanoseconds
                )
                guard let sink else { continue }
                sink.appendPCM(ScreenAudioPCMBlock(
                    samples: packet.pcm.prefix(usable),
                    format: .int16,
                    sampleRate: Self.sampleRate,
                    channels: Self.channels,
                    hostNanoseconds: host
                ))
            }
            // The Emulator ended the stream; a normal stop cancels the task before it gets here.
            if !state.withLock({ $0.stopped }) { fail(nil) }
        } catch is CancellationError {
            AndroidLog.stream.debug("android_emulator_audio_cancelled serial=\(serial, privacy: .private)")
        } catch {
            if state.withLock({ $0.stopped }) {
                AndroidLog.stream.debug(
                    "android_emulator_audio_ended_after_stop serial=\(serial, privacy: .private) error=\(error: error)"
                )
            } else {
                fail(error)
            }
        }
    }

    /// Setup or mid-recording failure: the video carries on. Sound already written is kept (the file ends at the last
    /// sample); with none written the sound reports `capture_failed`.
    private func fail(_ error: (any Error)?) {
        let sink = state.withLock { state -> ScreenAudioWriter?? in
            guard !state.failed, !state.stopped else { return nil }
            state.failed = true
            return .some(state.sink)
        }
        guard let sink else { return }
        if let error {
            AndroidLog.stream.error(
                "android_emulator_audio_failed serial=\(serial, privacy: .private) error=\(error: error) fatal=false"
            )
        } else {
            AndroidLog.stream.error(
                "android_emulator_audio_failed serial=\(serial, privacy: .private) reason=stream_ended fatal=false"
            )
        }
        sink?.markInterrupted()
    }
}

/// The Emulator stamps a packet when it hands it over, so stamps of continuous sound swing by about 12 ms either
/// way (measured over 14 recordings). Taken as they come, each late one opens a few milliseconds of silence in
/// the middle of a word. A packet that is late by no more than the tolerance continues the sound before it; a
/// later one follows a real pause and keeps its own stamp.
struct AndroidEmulatorAudioStamps {
    static let toleranceMicroseconds: UInt64 = 30_000

    private let sampleRate: Int
    /// The stamp the current stretch of continuous sound starts at, and its frames so far.
    private var stretch: (start: UInt64, frames: Int)?

    init(sampleRate: Int) {
        self.sampleRate = sampleRate
    }

    mutating func steady(_ stamp: UInt64, frames: Int) -> UInt64 {
        if let current = stretch {
            let expected = current.start + UInt64(current.frames) * 1_000_000 / UInt64(sampleRate)
            if stamp <= expected + Self.toleranceMicroseconds {
                stretch = (current.start, current.frames + frames)
                return expected
            }
        }
        stretch = (stamp, frames)
        return stamp
    }
}
#endif
