import AVFoundation
import CoreMedia
import Foundation

/// One caption of an exported video, in seconds of the video.
public struct VideoCaption: Sendable, Hashable {
    public let text: String
    public let start: Double
    public let end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// Captions as a SubRip (`.srt`) file: the format every player and editor reads.
public enum SubRipFormat {
    public static func text(_ captions: [VideoCaption]) -> String {
        var lines: [String] = []
        for (index, caption) in captions.enumerated() {
            lines.append("\(index + 1)")
            lines.append("\(timestamp(caption.start)) --> \(timestamp(caption.end))")
            // A blank line ends a cue: a phrase's own line breaks become spaces.
            lines.append(caption.text.split(whereSeparator: \.isNewline).joined(separator: " "))
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// `HH:MM:SS,mmm`.
    static func timestamp(_ seconds: Double) -> String {
        let milliseconds = Int((max(0, seconds) * 1000).rounded())
        let hours = milliseconds / 3_600_000
        let minutes = milliseconds / 60000 % 60
        let wholeSeconds = milliseconds / 1000 % 60
        return String(format: "%02d:%02d:%02d,%03d", hours, minutes, wholeSeconds, milliseconds % 1000)
    }
}

/// A subtitle track (3GPP timed text, `tx3g`) written next to a video by the same `AVAssetWriter`,
/// interleaved with the picture by the caller like the sound (`pump` after each picture, `drain` at
/// the end). It is not enabled by default: a player offers it, never forces it on the picture.
///
/// Its samples cover the whole video: a caption's text while it is said and an empty sample
/// between captions, so one never stays on screen past its end. A failure drops the captions,
/// keeps the video and logs the cause.
public final class VideoCaptionTrackWriter {
    private let input: AVAssetWriterInput
    private let samples: [CMSampleBuffer]
    private var next = 0
    public private(set) var isFinished = false

    private init(input: AVAssetWriterInput, samples: [CMSampleBuffer]) {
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
            var cursor = 0.0
            for caption in captions where caption.end > max(caption.start, cursor) {
                if caption.start > cursor {
                    samples.append(try sample("", from: cursor, to: caption.start, format: format))
                }
                samples.append(try sample(caption.text, from: max(caption.start, cursor), to: caption.end, format: format))
                cursor = caption.end
            }
            if duration > cursor {
                samples.append(try sample("", from: cursor, to: duration, format: format))
            }
            writer.add(input)
            return VideoCaptionTrackWriter(input: input, samples: samples)
        } catch {
            MediaLog.render.debug("Video export without captions error=\(error: error)")
            return nil
        }
    }

    /// Writes the captions that begin up to `limit` on the video's clock, as far as the writer takes them.
    public func pump(upTo limit: CMTime) {
        guard !isFinished else { return }
        while input.isReadyForMoreMediaData {
            guard next < samples.count else {
                input.markAsFinished()
                isFinished = true
                return
            }
            let sample = samples[next]
            if CMSampleBufferGetPresentationTimeStamp(sample) > limit { return }
            guard input.append(sample) else {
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
        while !isFinished {
            pump(upTo: .positiveInfinity)
            if !isFinished { try await Task.sleep(for: .milliseconds(5)) }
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

    /// A `tx3g` sample: a big-endian 16-bit length, then the UTF-8 text.
    private static func sample(
        _ text: String,
        from start: Double,
        to end: Double,
        format: CMFormatDescription
    ) throws -> CMSampleBuffer {
        let utf8 = Array(text.utf8.prefix(Int(UInt16.max)))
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
            duration: CMTime(seconds: end - start, preferredTimescale: 1000),
            presentationTimeStamp: CMTime(seconds: start, preferredTimescale: 1000),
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
    case format(OSStatus)
    case sample(OSStatus)
}
