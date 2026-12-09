import Foundation
import Synchronization
import TrailLogging
import TrailRuntime
import TrailScreenRecording

/// The sound of one physical iPhone recording (iOS 27+, S3a): the DisplayService sound stream
/// (`CoreDeviceSystemAudio`, mode 6), added to the running video's client session, AAC-ELD written as it comes.
///
/// The video is never restarted for it (R1): the mirror's stream, or the one the recording opened, stays as it is
/// and the sound joins its session. No fallback transport: when the device refuses or the stream fails,
/// the recording says `.unavailable(.captureFailed)` (cause in the debug log) and the video carries on.
///
/// The sound session holds the iPhone microphone (R2), so it lives only while the recording runs: `begin()` opens it
/// (overlapping the video's wait for its first keyframe), `stop()` stops it by name, alone, leaving the video to the
/// mirror; the recorder calls `stop()` from its `onDetach` (normal stop, unexpected end or failed start).
///
/// Units read before `attach(_:)` are dropped (the writer starts the track where its first unit sits). Units go to
/// the writer on a serial queue of this source, never on the library's generation thread, which must not block.
final class IOSDeviceAudioSource: Sendable {
    private static let logger = TrailLogger(.ios, "device-audio")

    private struct State {
        var openTask: Task<Void, Never>?
        var stream: (any IOSDeviceAudioStream)?
        var format: IOSDeviceAudioFormat?
        var sink: ScreenAudioWriter?
        var failed = false
        var stopped = false
        var filledUnits: UInt64 = 0
    }

    private let screenStream: IOSDeviceScreenStreamHub
    private let deviceID: String
    private let delivery = DispatchQueue(label: "app.vivaz.trail.ios-device-audio")
    private let state = Mutex(State())

    init(screenStream: IOSDeviceScreenStreamHub, deviceID: String) {
        self.screenStream = screenStream
        self.deviceID = deviceID
    }

    /// Opens the sound stream on the device stream the recording subscribed to.
    func begin() {
        let task = Task { [self] in
            do {
                let audio = try await screenStream.openAudio(events: { [weak self] event in self?.receive(event) })
                let kept = state.withLock { state -> Bool in
                    guard !state.stopped, !state.failed else { return false }
                    state.stream = audio
                    state.format = audio.format
                    return true
                }
                if !kept {
                    // Stopped (or failed) while it opened: it must not outlive the recording.
                    await close(audio, stage: "open-after-stop")
                }
            } catch {
                Self.logger.debug(
                    "physical device sound did not open; the recording goes on without it",
                    ["device": .id(deviceID), "error.type": .type(of: error), "error": .error(error)]
                )
                fail()
            }
        }
        state.withLock { $0.openTask = task }
    }

    /// Gives the source the recording's writer; a source that already failed abandons it right away.
    func attach(_ sink: ScreenAudioWriter) {
        let failed = state.withLock { state -> Bool in
            state.sink = sink
            return state.failed
        }
        if failed { sink.abandon(reason: .captureFailed) }
    }

    /// Stops the sound stream on the device (by name; the video goes on). Idempotent.
    func stop() async {
        let task = state.withLock { state -> Task<Void, Never>? in
            state.stopped = true
            return state.openTask
        }
        // The open's own task closes a stream that arrives after the stop.
        await task?.value
        let taken = state.withLock { state -> (stream: (any IOSDeviceAudioStream)?, filled: UInt64) in
            defer { state.stream = nil }
            return (state.stream, state.filledUnits)
        }
        if taken.filled > 0 {
            Self.logger.debug(
                "physical device sound: lost packets were filled with silence",
                ["device": .id(deviceID), "units": .public(taken.filled)]
            )
        }
        guard let stream = taken.stream else { return }
        await close(stream, stage: "stop")
    }

    // MARK: - Library events (generation thread; must not block)

    private func receive(_ event: IOSDeviceAudioEvent) {
        switch event {
        case let .unit(payload, _, hostNanoseconds, filled):
            let target = state.withLock { state -> (ScreenAudioWriter, IOSDeviceAudioFormat)? in
                guard !state.failed, !state.stopped, let sink = state.sink, let format = state.format else { return nil }
                if filled { state.filledUnits &+= 1 }
                return (sink, format)
            }
            guard let target else { return }
            let (sink, format) = target
            let unit = ScreenAudioEncodedUnit(
                payload: payload,
                audioSpecificConfig: format.audioSpecificConfig,
                sampleRate: format.sampleRate,
                channels: format.channels,
                framesPerPacket: format.framesPerPacket,
                hostNanoseconds: hostNanoseconds
            )
            delivery.async { sink.appendEncoded(unit) }
        case let .stalled(detail):
            Self.logger.debug(
                "physical device sound stalled; the gap is filled when it comes back",
                ["device": .id(deviceID), "detail": .private(detail)]
            )
        case let .ended(detail):
            let stopped = state.withLock { $0.stopped }
            guard !stopped else { return }
            Self.logger.debug(
                "physical device sound ended during the recording; the video goes on",
                ["device": .id(deviceID), "detail": .private(detail)]
            )
            fail()
            // The stream is over on the device side; release the handle off this thread.
            Task { [self] in
                let stream = state.withLock { state -> (any IOSDeviceAudioStream)? in
                    defer { state.stream = nil }
                    return state.stream
                }
                if let stream { await close(stream, stage: "ended") }
            }
        case let .issue(detail):
            Self.logger.debug(
                "physical device sound: best-effort step failed",
                ["device": .id(deviceID), "detail": .private(detail)]
            )
        }
    }

    // MARK: - Helpers

    /// Marks the source failed and interrupts the writer: sound already written is kept, none written is
    /// `.captureFailed` (a no-op once it finished).
    private func fail() {
        let sink = state.withLock { state -> ScreenAudioWriter? in
            guard !state.failed else { return nil }
            state.failed = true
            return state.sink
        }
        guard let sink else { return }
        // After the units already queued, so the writer does not reopen on a late one.
        delivery.async { sink.markInterrupted() }
    }

    private func close(_ stream: any IOSDeviceAudioStream, stage: StaticString) async {
        do {
            try await stream.close()
        } catch {
            // Not confirmed: the sound stream belongs to the video's client session, so it ends with it at the
            // latest (and the orphan marker covers a daemon that dies first).
            Self.logger.debug(
                "physical device sound stop was not confirmed; it ends with the screen stream",
                [
                    "device": .id(deviceID),
                    "stage": .public(stage),
                    "error.type": .type(of: error),
                    "error": .error(error),
                ]
            )
        }
    }
}
