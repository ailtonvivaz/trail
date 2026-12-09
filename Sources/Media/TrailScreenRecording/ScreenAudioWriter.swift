@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// One block of interleaved PCM from a source that hands over raw samples (iOS Simulator tap, Android capture).
package struct ScreenAudioPCMBlock: Sendable {
    package enum SampleFormat: Sendable, Equatable {
        case float32
        case int16

        package var bytesPerSample: Int {
            switch self {
            case .float32: 4
            case .int16: 2
            }
        }
    }

    package let samples: Data
    package let format: SampleFormat
    package let sampleRate: Int
    package let channels: Int
    /// Host uptime of the block's first sample (`ScreenAudioHostTime`).
    package let hostNanoseconds: UInt64

    package init(samples: Data, format: SampleFormat, sampleRate: Int, channels: Int, hostNanoseconds: UInt64) {
        self.samples = samples
        self.format = format
        self.sampleRate = sampleRate
        self.channels = channels
        self.hostNanoseconds = hostNanoseconds
    }

    var frameCount: Int {
        let frameBytes = format.bytesPerSample * max(channels, 1)
        return samples.count / frameBytes
    }
}

/// One AAC-ELD access unit from a source that already encodes (the iPhone), written without decoding.
package struct ScreenAudioEncodedUnit: Sendable {
    package let payload: Data
    /// The stream's AudioSpecificConfig (S3a: `f8e65000`, 48 kHz stereo).
    package let audioSpecificConfig: Data
    package let sampleRate: Int
    package let channels: Int
    package let framesPerPacket: Int
    /// Host uptime of the unit's first sample (`ScreenAudioHostTime`).
    package let hostNanoseconds: UInt64

    package init(
        payload: Data,
        audioSpecificConfig: Data,
        sampleRate: Int = 48_000,
        channels: Int = 2,
        framesPerPacket: Int = 480,
        hostNanoseconds: UInt64
    ) {
        self.payload = payload
        self.audioSpecificConfig = audioSpecificConfig
        self.sampleRate = sampleRate
        self.channels = channels
        self.framesPerPacket = framesPerPacket
        self.hostNanoseconds = hostNanoseconds
    }
}

/// Owner of one recording's `audio.m4a`: takes sound from a source on the source's own queue and writes it on
/// the recording's clock, so the file lines up with the video.
///
/// - PCM (`appendPCM`) becomes AAC-LC 48 kHz stereo 128 kbps. A gap between blocks, or before the first one,
///   becomes silence, so the track is continuous from the recording's zero and `finish` pads it to the video's end.
/// - AAC-ELD (`appendEncoded`) is written as it comes, with no decode and no silence filling (the iPhone's stream
///   is continuous); the track starts where the first unit sits on the recording clock.
///
/// A failure never reaches the video: the file is dropped, the cause goes to the debug log and `finish` reports
/// `.unavailable(.captureFailed)`. A source that fails after it recorded sound calls `markInterrupted()`
/// instead: the file is kept and ends at the last sample. A source feeds one kind only; the first call decides it.
///
/// Nothing is dropped silently: when the writer input is busy a block waits in a bounded queue, and the
/// planner counts only samples that were appended or queued, so a gap is always filled with silence later.
///
/// Safe to call from any queue; calls are serialized.
package final class ScreenAudioWriter: Sendable {
    package static let fileName = "audio.m4a"
    package static let outputSampleRate = 48_000
    package static let outputChannels = 2
    package static let outputBitRate = 128_000
    /// How long `finish` waits for the writer to take the backlog and the padding.
    private static let flushTimeout: Duration = .seconds(5)

    private let url: URL
    private let clockMap: ScreenAudioClockMap
    private let recordingClock: any RuntimeClock
    private let hostNow: @Sendable () -> UInt64
    private let pipeline: Mutex<Pipeline>
    private let finishing = Mutex<Task<ScreenVideoSound, Never>?>(nil)

    /// - Parameters:
    ///   - directory: The recording's folder; the file is `audio.m4a` in it.
    ///   - timeline: The video's timeline, whose zero is the recording's zero.
    ///   - clock: The recording clock the timeline's zero is on.
    ///   - hostNow: Host uptime in nanoseconds; injectable for tests.
    package init(
        directory: URL,
        timeline: ScreenVideoTimeline,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        hostNow: @escaping @Sendable () -> UInt64 = ScreenAudioHostTime.now
    ) {
        url = directory.appendingPathComponent(Self.fileName)
        clockMap = ScreenAudioClockMap(zeroNanoseconds: timeline.startedAtMonotonicNanoseconds)
        recordingClock = clock
        self.hostNow = hostNow
        pipeline = Mutex(Pipeline(url: directory.appendingPathComponent(Self.fileName)))
    }

    /// Appends a block of interleaved PCM.
    package func appendPCM(_ block: ScreenAudioPCMBlock) {
        let offset = offset(forHost: block.hostNanoseconds)
        pipeline.withLock { $0.appendPCM(block, offsetNanoseconds: offset) }
    }

    /// Appends one AAC-ELD access unit.
    package func appendEncoded(_ unit: ScreenAudioEncodedUnit) {
        let offset = offset(forHost: unit.hostNanoseconds)
        pipeline.withLock { $0.appendEncoded(unit, offsetNanoseconds: offset) }
    }

    /// The source cannot deliver (permission refused, OS too old): drops the file and makes `finish` report
    /// `reason`. A no-op once the writer has failed or finished.
    package func abandon(reason: ScreenVideoSoundUnavailableReason) {
        pipeline.withLock { $0.abandon(reason: reason) }
    }

    /// The source failed after it had delivered sound: stops accepting input and keeps what was written. `finish`
    /// closes the file at the last sample (no padding to the video's end) and reports `.recorded` with that
    /// duration. With nothing usable written it behaves like `abandon(reason: .captureFailed)`. A no-op once the
    /// writer has failed or finished.
    package func markInterrupted() {
        pipeline.withLock { $0.markInterrupted() }
    }

    /// Closes the file at the video's end (`endingAtOffset`, nanoseconds on the recording clock, i.e. the
    /// video's `durationNanoseconds`), padding a PCM track with silence up to it. Idempotent: later calls
    /// return the first result.
    package func finish(endingAtOffset endOffsetNanoseconds: UInt64) async -> ScreenVideoSound {
        let task = finishing.withLock { current -> Task<ScreenVideoSound, Never> in
            if let current { return current }
            let task = Task { await self.finishOnce(endOffsetNanoseconds: endOffsetNanoseconds) }
            current = task
            return task
        }
        return await task.value
    }

    private func offset(forHost host: UInt64) -> UInt64 {
        // Both clocks read together, per block (the recording clock counts sleep, the host does not).
        let nowHost = hostNow()
        let nowRecording = recordingClock.now()
        return clockMap.offset(
            hostNanoseconds: host,
            nowHostNanoseconds: nowHost,
            nowRecordingNanoseconds: nowRecording
        )
    }

    private func finishOnce(endOffsetNanoseconds: UInt64) async -> ScreenVideoSound {
        // The padding and the backlog wait for the writer here, off the sources' queues, for a bounded time.
        let deadline = ContinuousClock.now.advanced(by: Self.flushTimeout)
        while true {
            let state = pipeline.withLock { $0.flush(endOffsetNanoseconds: endOffsetNanoseconds) }
            if state == .complete { break }
            if ContinuousClock.now >= deadline {
                MediaLog.recording.debug("Screen audio writer stayed busy at the end; closing with what it holds")
                break
            }
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                MediaLog.recording.debug("Screen audio flush was cancelled; closing with what it holds")
                break
            }
        }
        let closing = pipeline.withLock { $0.beginFinish(endOffsetNanoseconds: endOffsetNanoseconds) }
        switch closing {
        case let .done(sound):
            return sound
        case let .closing(box):
            await box.writer.finishWriting()
            return pipeline.withLock { $0.completeFinish(writer: box.writer) }
        }
    }
}

// MARK: - Pipeline

private struct WriterBox: @unchecked Sendable {
    let writer: AVAssetWriter
}

private enum Closing: Sendable {
    case done(ScreenVideoSound)
    case closing(WriterBox)
}

/// The writer's state, always used under the owner's mutex.
private struct Pipeline {
    private enum Mode {
        case idle
        case pcm(PCMTrack)
        case encoded(EncodedTrack)
        case closing
        case ended(ScreenVideoSound)
    }

    /// What the writer input has not taken yet, in order, bounded by `maxFrames`.
    private final class OutputQueue {
        let writer: AVAssetWriter
        let input: AVAssetWriterInput
        let maxFrames: Int
        private var waiting: [(buffer: CMSampleBuffer, frames: Int)] = []
        private var waitingFrames = 0
        private var overflowLogged = false

        init(writer: AVAssetWriter, input: AVAssetWriterInput, maxFrames: Int) {
            self.writer = writer
            self.input = input
            self.maxFrames = maxFrames
        }

        var isEmpty: Bool { waiting.isEmpty }

        /// Hands the oldest waiting buffers to the input while it takes them.
        func drain() throws {
            while let first = waiting.first, input.isReadyForMoreMediaData {
                guard input.append(first.buffer) else {
                    throw writer.error ?? SoundError(description: "the audio append was refused")
                }
                waiting.removeFirst()
                waitingFrames -= first.frames
            }
        }

        /// Appends the buffer, or queues it behind the waiting ones. False only when the queue is full: the
        /// caller then does not count the buffer as written.
        func offer(_ buffer: CMSampleBuffer, frames: Int, label: StaticString) throws -> Bool {
            try drain()
            if waiting.isEmpty, input.isReadyForMoreMediaData {
                guard input.append(buffer) else {
                    throw writer.error ?? SoundError(description: "the audio append was refused")
                }
                return true
            }
            guard waitingFrames + frames <= maxFrames else {
                if !overflowLogged {
                    overflowLogged = true
                    MediaLog.recording.debug(
                        "Screen audio writer stayed busy past its queue; a buffer is not kept",
                        ["kind": .public(label), "queuedFrames": .public(waitingFrames)]
                    )
                }
                return false
            }
            waiting.append((buffer, frames))
            waitingFrames += frames
            return true
        }
    }

    private final class PCMTrack {
        let writer: AVAssetWriter
        let input: AVAssetWriterInput
        let format: CMAudioFormatDescription
        let queue: OutputQueue
        var planner = ScreenAudioGapPlanner(sampleRate: ScreenAudioWriter.outputSampleRate)
        var converter: AVAudioConverter?
        var converterKey: ConverterKey?
        /// Whether a block from the source (not only silence) was written.
        var wroteSound = false

        init(writer: AVAssetWriter, input: AVAssetWriterInput, format: CMAudioFormatDescription) {
            self.writer = writer
            self.input = input
            self.format = format
            queue = OutputQueue(writer: writer, input: input, maxFrames: Pipeline.maxQueuedFrames)
        }
    }

    private struct ConverterKey: Equatable {
        let format: ScreenAudioPCMBlock.SampleFormat
        let sampleRate: Int
        let channels: Int
    }

    private final class EncodedTrack {
        let writer: AVAssetWriter
        let input: AVAssetWriterInput
        let format: CMAudioFormatDescription
        let startNanoseconds: UInt64
        let sampleRate: Int
        let channels: Int
        let framesPerPacket: Int
        let queue: OutputQueue
        var packets = 0

        init(
            writer: AVAssetWriter,
            input: AVAssetWriterInput,
            format: CMAudioFormatDescription,
            startNanoseconds: UInt64,
            unit: ScreenAudioEncodedUnit
        ) {
            self.writer = writer
            self.input = input
            self.format = format
            self.startNanoseconds = startNanoseconds
            sampleRate = unit.sampleRate
            channels = unit.channels
            framesPerPacket = unit.framesPerPacket
            queue = OutputQueue(writer: writer, input: input, maxFrames: Pipeline.maxQueuedPackets * unit.framesPerPacket)
        }
    }

    private struct SoundError: Error, CustomStringConvertible {
        let description: String
    }

    private static func makeOutputFormat() throws -> AVAudioFormat {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(ScreenAudioWriter.outputSampleRate),
            channels: AVAudioChannelCount(ScreenAudioWriter.outputChannels),
            interleaved: true
        ) else { throw SoundError(description: "no 48 kHz stereo output format") }
        return format
    }
    /// One silence buffer covers a gap up to this long.
    private static let maxChunkFrames = ScreenAudioWriter.outputSampleRate * 10
    /// What may wait for a busy writer: 30 s of PCM, 1500 AAC-ELD packets (30 s at 480 frames).
    fileprivate static let maxQueuedFrames = ScreenAudioWriter.outputSampleRate * 30
    fileprivate static let maxQueuedPackets = 1_500

    private let url: URL
    private var mode = Mode.idle
    /// Set by `markInterrupted()`: no more input, and the file ends at the last sample.
    private var interrupted = false

    init(url: URL) {
        self.url = url
    }

    // MARK: PCM

    mutating func appendPCM(_ block: ScreenAudioPCMBlock, offsetNanoseconds: UInt64) {
        do {
            let track: PCMTrack
            switch mode {
            case .idle:
                track = try openPCM()
                mode = .pcm(track)
            case let .pcm(open):
                track = open
            case .encoded:
                throw SoundError(description: "a PCM block arrived on an encoded track")
            case .closing, .ended:
                return
            }
            guard !interrupted else { return }
            let frames = try convert(block, track: track)
            let silence = track.planner.silenceFrames(beforeBlockAt: offsetNanoseconds)
            guard try writeSilence(frames: silence, track: track) else {
                // The gap did not fit; the block would sit at the wrong time. The next block refills the gap.
                return
            }
            _ = try writeFloatFrames(frames, track: track, isSound: true)
        } catch {
            fail(stage: "append-pcm", error: error)
        }
    }

    private func openPCM() throws -> PCMTrack {
        let format = try Self.makeLPCMFormatDescription()
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: ScreenAudioWriter.outputSampleRate,
            AVNumberOfChannelsKey: ScreenAudioWriter.outputChannels,
            AVEncoderBitRateKey: ScreenAudioWriter.outputBitRate,
        ]
        let (writer, input) = try makeWriter(settings: settings, hint: format)
        writer.startSession(atSourceTime: .zero)
        return PCMTrack(writer: writer, input: input, format: format)
    }

    /// Converts to Float32 interleaved 48 kHz stereo.
    private func convert(_ block: ScreenAudioPCMBlock, track: PCMTrack) throws -> [Float] {
        let frameCount = block.frameCount
        guard frameCount > 0, block.channels > 0, block.sampleRate > 0 else { return [] }
        let outChannels = ScreenAudioWriter.outputChannels
        if block.format == .float32, block.sampleRate == ScreenAudioWriter.outputSampleRate, block.channels == outChannels {
            return block.samples.withUnsafeBytes { raw in
                Array(raw.bindMemory(to: Float.self).prefix(frameCount * outChannels))
            }
        }
        guard let inFormat = AVAudioFormat(
            commonFormat: block.format == .float32 ? .pcmFormatFloat32 : .pcmFormatInt16,
            sampleRate: Double(block.sampleRate),
            channels: AVAudioChannelCount(block.channels),
            interleaved: true
        ) else {
            throw SoundError(description: "unsupported input format \(block.sampleRate) Hz, \(block.channels) channels")
        }
        let outputFormat = try Self.makeOutputFormat()
        let key = ConverterKey(format: block.format, sampleRate: block.sampleRate, channels: block.channels)
        if track.converterKey != key {
            guard let converter = AVAudioConverter(from: inFormat, to: outputFormat) else {
                throw SoundError(description: "no converter for \(block.sampleRate) Hz, \(block.channels) channels")
            }
            track.converter = converter
            track.converterKey = key
        }
        guard let converter = track.converter,
              let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(frameCount))
        else { throw SoundError(description: "could not allocate the input buffer") }
        inBuffer.frameLength = AVAudioFrameCount(frameCount)
        let byteCount = frameCount * block.format.bytesPerSample * block.channels
        block.samples.withUnsafeBytes { raw in
            if let destination = inBuffer.mutableAudioBufferList.pointee.mBuffers.mData, let source = raw.baseAddress {
                memcpy(destination, source, byteCount)
            }
        }
        let capacity = AVAudioFrameCount(
            frameCount * ScreenAudioWriter.outputSampleRate / block.sampleRate + 64
        )
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            throw SoundError(description: "could not allocate the output buffer")
        }
        nonisolated(unsafe) var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: outBuffer, error: &conversionError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inBuffer
        }
        if status == .error {
            throw conversionError ?? SoundError(description: "the converter failed")
        }
        let outFrames = Int(outBuffer.frameLength)
        guard outFrames > 0, let data = outBuffer.audioBufferList.pointee.mBuffers.mData else { return [] }
        let floats = data.assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: floats, count: outFrames * outChannels))
    }

    /// Writes `frames` of silence, one buffer per `maxChunkFrames`. True when all of it was appended or queued;
    /// the planner counts only what was.
    @discardableResult
    private func writeSilence(frames: Int, track: PCMTrack) throws -> Bool {
        var remaining = frames
        while remaining > 0 {
            let chunk = min(remaining, Self.maxChunkFrames)
            let accepted = try writeFloatFrames(
                [Float](repeating: 0, count: chunk * ScreenAudioWriter.outputChannels),
                track: track,
                isSound: false
            )
            guard accepted else { return false }
            remaining -= chunk
        }
        return true
    }

    /// Appends or queues the samples. False when the writer is busy and its queue is full: nothing was
    /// written and the planner did not move.
    private func writeFloatFrames(_ samples: [Float], track: PCMTrack, isSound: Bool) throws -> Bool {
        let frames = samples.count / ScreenAudioWriter.outputChannels
        guard frames > 0 else { return true }
        let pts = CMTime(value: CMTimeValue(track.planner.framesWritten), timescale: CMTimeScale(ScreenAudioWriter.outputSampleRate))
        let buffer = try samples.withUnsafeBytes { raw in
            try Self.makeSampleBuffer(bytes: raw, count: samples.count * MemoryLayout<Float>.size, sampleCount: frames, pts: pts, format: track.format, packets: nil)
        }
        guard try track.queue.offer(buffer, frames: frames, label: "pcm") else { return false }
        track.planner.didWrite(frames: frames)
        if isSound { track.wroteSound = true }
        return true
    }

    // MARK: Encoded (AAC-ELD passthrough)

    mutating func appendEncoded(_ unit: ScreenAudioEncodedUnit, offsetNanoseconds: UInt64) {
        do {
            let track: EncodedTrack
            switch mode {
            case .idle:
                track = try openEncoded(unit, startNanoseconds: offsetNanoseconds)
                mode = .encoded(track)
            case let .encoded(open):
                track = open
            case .pcm:
                throw SoundError(description: "an encoded unit arrived on a PCM track")
            case .closing, .ended:
                return
            }
            guard !interrupted else { return }
            let pts = CMTime(
                value: CMTimeValue(track.packets * track.framesPerPacket),
                timescale: CMTimeScale(track.sampleRate)
            )
            let size = unit.payload.count
            var description = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(size)
            )
            let buffer = try unit.payload.withUnsafeBytes { raw in
                try Self.makeSampleBuffer(bytes: raw, count: size, sampleCount: 1, pts: pts, format: track.format, packets: &description)
            }
            // A packet the full queue cannot hold still takes its place on the clock (the stream has no gap filling).
            track.packets += 1
            _ = try track.queue.offer(buffer, frames: track.framesPerPacket, label: "aac-eld")
        } catch {
            fail(stage: "append-encoded", error: error)
        }
    }

    private func openEncoded(_ unit: ScreenAudioEncodedUnit, startNanoseconds: UInt64) throws -> EncodedTrack {
        let format = try Self.makeELDFormatDescription(unit)
        let (writer, input) = try makeWriter(settings: nil, hint: format)
        writer.startSession(atSourceTime: .zero)
        return EncodedTrack(writer: writer, input: input, format: format, startNanoseconds: startNanoseconds, unit: unit)
    }

    // MARK: Lifecycle

    mutating func abandon(reason: ScreenVideoSoundUnavailableReason) {
        switch mode {
        case .closing, .ended:
            return
        case .idle:
            break
        case let .pcm(track):
            track.writer.cancelWriting()
        case let .encoded(track):
            track.writer.cancelWriting()
        }
        removeFile(stage: "abandon")
        mode = .ended(.unavailable(reason))
    }

    mutating func markInterrupted() {
        switch mode {
        case .closing, .ended:
            return
        case .idle:
            abandon(reason: .captureFailed)
            return
        case let .pcm(track):
            guard track.wroteSound else {
                abandon(reason: .captureFailed)
                return
            }
            interrupted = true
        case let .encoded(track):
            guard track.packets > 0 else {
                abandon(reason: .captureFailed)
                return
            }
            interrupted = true
        }
        MediaLog.recording.debug("Screen audio source failed mid-recording; keeping what was written")
    }

    enum FlushState: Equatable {
        case complete
        case waiting
    }

    /// Moves the backlog into the writer and writes the padding. `.waiting` while the writer is busy.
    mutating func flush(endOffsetNanoseconds: UInt64) -> FlushState {
        switch mode {
        case .idle:
            // Nothing arrived: a silent simulator. The track is silence for the whole video.
            guard endOffsetNanoseconds > 0 else { return .complete }
            do {
                mode = .pcm(try openPCM())
            } catch {
                fail(stage: "open-silent", error: error)
                return .complete
            }
            return flush(endOffsetNanoseconds: endOffsetNanoseconds)
        case let .pcm(track):
            do {
                try track.queue.drain()
                if !interrupted {
                    try writeSilence(frames: track.planner.paddingFrames(upTo: endOffsetNanoseconds), track: track)
                    try track.queue.drain()
                }
                let padded = interrupted || track.planner.paddingFrames(upTo: endOffsetNanoseconds) == 0
                return padded && track.queue.isEmpty ? .complete : .waiting
            } catch {
                fail(stage: "flush", error: error)
                return .complete
            }
        case let .encoded(track):
            do {
                try track.queue.drain()
                return track.queue.isEmpty ? .complete : .waiting
            } catch {
                fail(stage: "flush", error: error)
                return .complete
            }
        default:
            return .complete
        }
    }

    /// Deletes the file; a missing file is expected, any other failure goes to the debug log.
    private func removeFile(stage: StaticString) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
            return
        } catch {
            MediaLog.recording.debug(
                "Screen audio file could not be removed",
                ["stage": .public(stage), "cause": .error(error)]
            )
        }
    }

    /// Pads, marks the input finished and hands the writer over to be closed outside the lock.
    mutating func beginFinish(endOffsetNanoseconds: UInt64) -> Closing {
        switch mode {
        case .ended(let sound):
            return .done(sound)
        case .closing:
            return .done(.unavailable(.captureFailed))
        case .idle:
            // Nothing arrived: a silent simulator. The track is silence for the whole video.
            guard endOffsetNanoseconds > 0 else {
                MediaLog.recording.debug("Screen audio finished before any sound or video time; nothing to write")
                mode = .ended(.unavailable(.captureFailed))
                return .done(.unavailable(.captureFailed))
            }
            do {
                let track = try openPCM()
                mode = .pcm(track)
            } catch {
                fail(stage: "open-silent", error: error)
                return .done(endedSound)
            }
            return beginFinish(endOffsetNanoseconds: endOffsetNanoseconds)
        case let .pcm(track):
            do {
                // `flush` did this already; what is left here is what the bounded wait gave up on.
                try track.queue.drain()
            } catch {
                fail(stage: "pad", error: error)
                return .done(endedSound)
            }
            track.input.markAsFinished()
            lastClosed = mode
            mode = .closing
            return .closing(WriterBox(writer: track.writer))
        case let .encoded(track):
            do {
                try track.queue.drain()
            } catch {
                fail(stage: "close", error: error)
                return .done(endedSound)
            }
            track.input.markAsFinished()
            lastClosed = mode
            mode = .closing
            return .closing(WriterBox(writer: track.writer))
        }
    }

    private var endedSound: ScreenVideoSound {
        if case let .ended(sound) = mode { return sound }
        return .unavailable(.captureFailed)
    }

    /// Reads what the closed file holds. Called after `finishWriting`.
    mutating func completeFinish(writer: AVAssetWriter) -> ScreenVideoSound {
        guard writer.status == .completed else {
            MediaLog.recording.debug(
                "Screen audio file did not close cleanly; dropping it",
                ["status": .public(writer.status.rawValue), "cause": Self.causeValue(writer.error)]
            )
            removeFile(stage: "close")
            return finalize(.unavailable(.captureFailed))
        }
        let byteCount: UInt64
        do {
            byteCount = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        } catch {
            MediaLog.recording.debug("Screen audio file size unreadable", ["cause": .error(error)])
            byteCount = 0
        }
        let track: ScreenAudioTrack
        switch lastClosed {
        case let .pcm(pcm):
            track = ScreenAudioTrack(
                file: ScreenAudioWriter.fileName,
                startNanoseconds: 0,
                codec: .aac,
                sampleRate: ScreenAudioWriter.outputSampleRate,
                channels: ScreenAudioWriter.outputChannels,
                byteCount: byteCount,
                durationNanoseconds: ScreenAudioGapPlanner.nanoseconds(
                    frames: pcm.planner.framesWritten,
                    sampleRate: ScreenAudioWriter.outputSampleRate
                )
            )
        case let .encoded(encoded):
            track = ScreenAudioTrack(
                file: ScreenAudioWriter.fileName,
                startNanoseconds: encoded.startNanoseconds,
                codec: .aacEld,
                sampleRate: encoded.sampleRate,
                channels: encoded.channels,
                byteCount: byteCount,
                durationNanoseconds: ScreenAudioGapPlanner.nanoseconds(
                    frames: encoded.packets * encoded.framesPerPacket,
                    sampleRate: encoded.sampleRate
                )
            )
        default:
            return finalize(.unavailable(.captureFailed))
        }
        return finalize(.recorded(track))
    }

    private var lastClosed: Mode = .idle

    private static func causeValue(_ error: (any Error)?) -> TrailLogValue {
        guard let error else { return .public("none") }
        return .error(error)
    }

    private mutating func finalize(_ sound: ScreenVideoSound) -> ScreenVideoSound {
        mode = .ended(sound)
        return sound
    }

    /// Drops the file, keeps the video: logs the cause and settles on `capture_failed`.
    private mutating func fail(stage: StaticString, error: any Error) {
        MediaLog.recording.debug(
            "Screen audio failed; the sound is dropped and the video goes on",
            ["stage": .public(stage), "cause": .error(error)]
        )
        switch mode {
        case let .pcm(track): track.writer.cancelWriting()
        case let .encoded(track): track.writer.cancelWriting()
        default: break
        }
        removeFile(stage: "fail")
        mode = .ended(.unavailable(.captureFailed))
    }

    // MARK: Builders

    private func makeWriter(
        settings: [String: Any]?,
        hint: CMAudioFormatDescription
    ) throws -> (AVAssetWriter, AVAssetWriterInput) {
        removeFile(stage: "open")
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: hint)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw SoundError(description: "the writer refused the audio input")
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? SoundError(description: "the writer did not start")
        }
        return (writer, input)
    }

    private static func makeLPCMFormatDescription() throws -> CMAudioFormatDescription {
        var description = AudioStreamBasicDescription(
            mSampleRate: Float64(ScreenAudioWriter.outputSampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size * ScreenAudioWriter.outputChannels),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size * ScreenAudioWriter.outputChannels),
            mChannelsPerFrame: UInt32(ScreenAudioWriter.outputChannels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var format: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &description,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &format
        )
        guard status == noErr, let format else {
            throw SoundError(description: "CMAudioFormatDescriptionCreate (PCM) failed: \(status)")
        }
        return format
    }

    private static func makeELDFormatDescription(_ unit: ScreenAudioEncodedUnit) throws -> CMAudioFormatDescription {
        var description = AudioStreamBasicDescription(
            mSampleRate: Float64(unit.sampleRate),
            mFormatID: kAudioFormatMPEG4AAC_ELD,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(unit.framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(unit.channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        let cookie = ScreenAudioMagicCookie.esds(audioSpecificConfig: unit.audioSpecificConfig)
        var format: CMAudioFormatDescription?
        let status = cookie.withUnsafeBytes { raw in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &description,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: raw.count,
                magicCookie: raw.baseAddress,
                extensions: nil,
                formatDescriptionOut: &format
            )
        }
        guard status == noErr, let format else {
            throw SoundError(description: "CMAudioFormatDescriptionCreate (AAC-ELD) failed: \(status)")
        }
        return format
    }

    private static func makeSampleBuffer(
        bytes: UnsafeRawBufferPointer,
        count: Int,
        sampleCount: Int,
        pts: CMTime,
        format: CMAudioFormatDescription,
        packets: UnsafePointer<AudioStreamPacketDescription>?
    ) throws -> CMSampleBuffer {
        guard let base = bytes.baseAddress, count > 0 else {
            throw SoundError(description: "empty audio payload")
        }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        )
        guard status == kCMBlockBufferNoErr, let block else {
            throw SoundError(description: "CMBlockBufferCreateWithMemoryBlock failed: \(status)")
        }
        status = CMBlockBufferReplaceDataBytes(
            with: base,
            blockBuffer: block,
            offsetIntoDestination: 0,
            dataLength: count
        )
        guard status == kCMBlockBufferNoErr else {
            throw SoundError(description: "CMBlockBufferReplaceDataBytes failed: \(status)")
        }
        var sampleBuffer: CMSampleBuffer?
        status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: sampleCount,
            presentationTimeStamp: pts,
            packetDescriptions: packets,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw SoundError(description: "CMAudioSampleBufferCreateReadyWithPacketDescriptions failed: \(status)")
        }
        return sampleBuffer
    }
}

/// Wraps an AudioSpecificConfig into the MPEG-4 elementary stream descriptor ("esds" payload) Core Audio takes as
/// the magic cookie of an AAC format.
package enum ScreenAudioMagicCookie {
    package static func esds(audioSpecificConfig asc: Data) -> Data {
        // DecoderSpecificInfo (tag 5) inside DecoderConfigDescriptor (tag 4) inside ES_Descriptor (tag 3).
        // Every length here is below 128, so each fits one byte.
        let decoderSpecific = Data([0x05, UInt8(asc.count)]) + asc
        var decoderConfig = Data([0x40, 0x15, 0x00, 0x00, 0x00])  // AAC, audio stream, buffer size 0
        decoderConfig += Data(repeating: 0, count: 8)  // max and average bit rate unknown
        decoderConfig += decoderSpecific
        let config = Data([0x04, UInt8(decoderConfig.count)]) + decoderConfig
        let slConfig = Data([0x06, 0x01, 0x02])
        var descriptor = Data([0x00, 0x00, 0x00])  // ES_ID 0, no flags
        descriptor += config
        descriptor += slConfig
        return Data([0x03, UInt8(descriptor.count)]) + descriptor
    }
}
