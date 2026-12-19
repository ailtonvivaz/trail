import AVFoundation
import CoreMedia
import Foundation

/// One caption of an exported video, in seconds of the video.
public struct VideoCaption: Sendable, Hashable {
    public let text: String
    public let start: Double
    public let end: Double
    /// When the voice would have said the whole text, when it was cut short before; else nil.
    public let wholeEnd: Double?

    public init(text: String, start: Double, end: Double, wholeEnd: Double? = nil) {
        self.text = text
        self.start = start
        self.end = end
        self.wholeEnd = wholeEnd
    }
}

/// A subtitle track (3GPP timed text, `tx3g`) written next to a video by the same `AVAssetWriter`,
/// interleaved with the picture by the caller (`pump` after each picture and while the picture
/// waits, `drain` at the end). It is not enabled by default: a player offers it, never forces it on the picture.
///
/// Its samples cover the whole video: a caption's text while it is said and an empty sample
/// between captions, so one never stays on screen past its end. A failure drops the captions,
/// keeps the video and logs the cause.
public final class VideoCaptionTrackWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let samples: [CMSampleBuffer]
    private var next = 0
    var samplesWritten: Int { next }
    private(set) var dropped = false
    public private(set) var isFinished = false

    private init(writer: AVAssetWriter, input: AVAssetWriterInput, samples: [CMSampleBuffer]) {
        self.writer = writer
        self.input = input
        self.samples = samples
    }

    /// Adds the track to `writer`; call before `writer.startWriting()`. Nil when there is nothing
    /// to show, or (logged) when the writer cannot take it.
    public static func attach(_ captions: [VideoCaption], duration: Double, to writer: AVAssetWriter) -> VideoCaptionTrackWriter? {
        guard !captions.isEmpty else { return nil }
        do {
            let format = try formatDescription()
            let input = AVAssetWriterInput(mediaType: .subtitle, outputSettings: nil, sourceFormatHint: format)
            input.marksOutputTrackAsEnabled = false
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw CaptionTrackError.input }
            var samples: [CMSampleBuffer] = []
            // In whole milliseconds, so captions in a row share the instant between them.
            var cursor: Int64 = 0
            for caption in captions {
                let start = max(milliseconds(caption.start), cursor)
                let end = milliseconds(caption.end)
                guard end > start else { continue }
                if start > cursor {
                    samples.append(try sample("", from: cursor, to: start, format: format))
                }
                samples.append(try sample(caption.text, from: start, to: end, format: format))
                cursor = end
            }
            let last = milliseconds(duration)
            if last > cursor {
                samples.append(try sample("", from: cursor, to: last, format: format))
            }
            writer.add(input)
            return VideoCaptionTrackWriter(writer: writer, input: input, samples: samples)
        } catch {
            MediaLog.render.debug("Video export without captions error=\(error: error)")
            return nil
        }
    }

    /// Writes as many captions as the writer takes now. There is no time limit: the writer holds the
    /// picture until this track has samples past it, and a caption sample can span seconds, so a
    /// limit on the picture's clock would leave the writer waiting for samples never given.
    public func pump() {
        guard !isFinished else { return }
        while !Task.isCancelled, input.isReadyForMoreMediaData {
            guard next < samples.count else {
                input.markAsFinished()
                isFinished = true
                return
            }
            guard input.append(samples[next]) else {
                dropped = true
                MediaLog.render.debug("Video export captions dropped: writer refused a caption sample")
                input.markAsFinished()
                isFinished = true
                return
            }
            next += 1
        }
    }

    /// Writes the rest of the captions, on the caller's actor (the exporter that owns the writer).
    public nonisolated(nonsending) func drain() async throws {
        var wait = VideoExportWait()
        while !isFinished {
            // A writer that failed or was cancelled never takes another sample.
            guard writer.status == .writing else {
                isFinished = true
                throw CaptionTrackError.writer(writer.error)
            }
            try Task.checkCancellation()
            pump()
            if !isFinished { try await wait.pause(captions: self) }
        }
    }

    /// Stops after the export failed or was cancelled.
    public func cancel() {
        isFinished = true
    }

    private static func formatDescription() throws -> CMFormatDescription {
        let white: [CFString: Any] = [
            kCMTextFormatDescriptionColor_Red: 255, kCMTextFormatDescriptionColor_Green: 255,
            kCMTextFormatDescriptionColor_Blue: 255, kCMTextFormatDescriptionColor_Alpha: 255,
        ]
        let clear: [CFString: Any] = [
            kCMTextFormatDescriptionColor_Red: 0, kCMTextFormatDescriptionColor_Green: 0,
            kCMTextFormatDescriptionColor_Blue: 0, kCMTextFormatDescriptionColor_Alpha: 0,
        ]
        let box: [CFString: Any] = [
            kCMTextFormatDescriptionRect_Top: 0, kCMTextFormatDescriptionRect_Left: 0,
            kCMTextFormatDescriptionRect_Bottom: 0, kCMTextFormatDescriptionRect_Right: 0,
        ]
        let style: [CFString: Any] = [
            kCMTextFormatDescriptionStyle_StartChar: 0, kCMTextFormatDescriptionStyle_EndChar: 0,
            kCMTextFormatDescriptionStyle_Font: 1, kCMTextFormatDescriptionStyle_FontFace: 0,
            kCMTextFormatDescriptionStyle_ForegroundColor: white, kCMTextFormatDescriptionStyle_FontSize: 18,
        ]
        let extensions: [CFString: Any] = [
            kCMTextFormatDescriptionExtension_DisplayFlags: 0,
            kCMTextFormatDescriptionExtension_BackgroundColor: clear,
            kCMTextFormatDescriptionExtension_DefaultTextBox: box,
            kCMTextFormatDescriptionExtension_DefaultStyle: style,
            kCMTextFormatDescriptionExtension_HorizontalJustification: 1,
            kCMTextFormatDescriptionExtension_VerticalJustification: -1,
            kCMTextFormatDescriptionExtension_FontTable: ["1": "Sans-Serif"],
        ]
        var format: CMFormatDescription?
        let status = CMFormatDescriptionCreate(
            allocator: nil,
            mediaType: kCMMediaType_Subtitle,
            mediaSubType: kCMTextFormatType_3GText,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &format
        )
        guard status == noErr, let format else { throw CaptionTrackError.format(status) }
        return format
    }

    private static func milliseconds(_ seconds: Double) -> Int64 { Int64((seconds * 1_000).rounded()) }

    /// A `tx3g` sample: a big-endian 16-bit length, then the UTF-8 text.
    private static func sample(
        _ text: String,
        from start: Int64,
        to end: Int64,
        format: CMFormatDescription
    ) throws -> CMSampleBuffer {
        // At most what the 16-bit length holds, cut between characters.
        var fitting = Substring(text)
        while fitting.utf8.count > Int(UInt16.max) { fitting = fitting.dropLast() }
        let utf8 = Array(fitting.utf8)
        var bytes = [UInt8(utf8.count >> 8), UInt8(utf8.count & 0xFF)] + utf8
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &block
        )
        guard status == noErr, let block else { throw CaptionTrackError.sample(status) }
        status = CMBlockBufferReplaceDataBytes(
            with: &bytes, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count
        )
        guard status == noErr else { throw CaptionTrackError.sample(status) }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: end - start, timescale: 1_000),
            presentationTimeStamp: CMTime(value: start, timescale: 1_000),
            decodeTimeStamp: .invalid
        )
        var size = bytes.count
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreate(
            allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample
        )
        guard status == noErr, let sample else { throw CaptionTrackError.sample(status) }
        return sample
    }
}

enum CaptionTrackError: Error {
    case input
    case writer((any Error)?)
    case format(OSStatus)
    case sample(OSStatus)
}
