#if canImport(AVFoundation)
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import TrailRuntime

/// CoreMedia format descriptions for AVCC (`avcC`, H.264) and HVCC (`hvcC`, HEVC) records, parsed by
/// `EncodedVideoConfiguration`, with the clean aperture of a padded picture.
///
/// Shared by physical iOS (HEVC) and Android (H.264 from a device or the Emulator) screen video so no
/// provider duplicates the clean-aperture math.
package enum EncodedVideoFormatDescription {
    package struct Configured: @unchecked Sendable {
        package let formatDescription: CMVideoFormatDescription
        package let nalUnitHeaderLength: Int
        package let codedSize: ScreenPixelSize
        package let visibleSize: ScreenPixelSize
    }

    /// Builds a `CMVideoFormatDescription` from an `avcC` (H.264) or `hvcC` (HEVC) payload.
    /// When `visibleSize` is smaller than the coded picture (a physical iPhone pads 1206×2622 to
    /// 1216×2656 at the right and bottom with no SPS conformance window), attaches a top-left
    /// `kCMFormatDescriptionExtension_CleanAperture` over the visible region.
    package static func make(
        codec: ScreenStreamCodec,
        configurationData: Data,
        visibleSize: ScreenPixelSize?
    ) throws -> Configured {
        let parsed = try EncodedVideoConfiguration.parameterSets(codec: codec, configurationData: configurationData)

        let allocated: [UnsafeMutablePointer<UInt8>] = parsed.sets.map { set in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            set.copyBytes(to: pointer, count: set.count)
            return pointer
        }
        defer { allocated.forEach { $0.deallocate() } }

        let pointers = allocated.map { UnsafePointer($0) }
        let sizes = parsed.sets.map(\.count)
        var description: CMFormatDescription?
        let status = pointers.withUnsafeBufferPointer { pointerBuffer in
            sizes.withUnsafeBufferPointer { sizeBuffer in
                switch codec {
                case .h264:
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parsed.sets.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        nalUnitHeaderLength: Int32(parsed.nalUnitHeaderLength),
                        formatDescriptionOut: &description
                    )
                case .hevc:
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parsed.sets.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        nalUnitHeaderLength: Int32(parsed.nalUnitHeaderLength),
                        extensions: nil,
                        formatDescriptionOut: &description
                    )
                }
            }
        }
        guard status == noErr, var formatDescription = description else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "CoreMedia rejected the video stream's decoder configuration.",
                details: [
                    .init(key: "codec", value: codec.rawValue),
                    .init(key: "osStatus", value: String(status)),
                ]
            )
        }

        let coded = CMVideoFormatDescriptionGetDimensions(formatDescription)
        let codedSize = try ScreenPixelSize(width: Int(coded.width), height: Int(coded.height))
        let resolvedVisible: ScreenPixelSize
        if let visibleSize,
           visibleSize.width <= codedSize.width,
           visibleSize.height <= codedSize.height
        {
            resolvedVisible = visibleSize
        } else {
            resolvedVisible = codedSize
        }

        if let cropped = try withCleanAperture(
            formatDescription,
            visible: CGSize(width: resolvedVisible.width, height: resolvedVisible.height)
        ) {
            formatDescription = cropped
        }

        return Configured(
            formatDescription: formatDescription,
            nalUnitHeaderLength: parsed.nalUnitHeaderLength,
            codedSize: codedSize,
            visibleSize: resolvedVisible
        )
    }

    /// Returns a copy of `description` carrying a top-left clean aperture over `visible`, or `nil`
    /// when `visible` matches (or exceeds) the coded picture dimensions.
    package static func withCleanAperture(
        _ description: CMVideoFormatDescription,
        visible: CGSize
    ) throws -> CMVideoFormatDescription? {
        let coded = CMVideoFormatDescriptionGetDimensions(description)
        let codedWidth = Double(coded.width)
        let codedHeight = Double(coded.height)
        guard visible.width > 0, visible.height > 0,
              visible.width <= codedWidth, visible.height <= codedHeight,
              visible.width < codedWidth || visible.height < codedHeight
        else { return nil }
        // Clean-aperture offsets are measured from the coded frame's center to the aperture's
        // center; the visible area sits at top-left, so its center lies left and above.
        let aperture: [CFString: Any] = [
            kCMFormatDescriptionKey_CleanApertureWidth: visible.width,
            kCMFormatDescriptionKey_CleanApertureHeight: visible.height,
            kCMFormatDescriptionKey_CleanApertureHorizontalOffset: (visible.width - codedWidth) / 2,
            kCMFormatDescriptionKey_CleanApertureVerticalOffset: (visible.height - codedHeight) / 2,
        ]
        var extensions = (CMFormatDescriptionGetExtensions(description) as? [CFString: Any]) ?? [:]
        extensions[kCMFormatDescriptionExtension_CleanAperture] = aperture
        var cropped: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: CMFormatDescriptionGetMediaSubType(description),
            width: coded.width,
            height: coded.height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &cropped
        )
        guard status == noErr, let cropped else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not apply the screen's visible clean aperture to the video format.",
                details: [.init(key: "osStatus", value: String(status))]
            )
        }
        return cropped
    }
}

/// The Mac's segment writer: `AVAssetWriter` into a fragmented MP4 (a fragment a second, so a
/// crash keeps what was recorded), passthrough with the record's format description.
///
/// Confined to its owning track; never accessed concurrently.
final class EncodedVideoSegmentWriter {
    static let fragmentIntervalSeconds = 1.0

    let visibleSize: ScreenPixelSize
    private let format: EncodedVideoFormatDescription.Configured
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput

    init(url: URL, codec: ScreenStreamCodec, configurationData: Data, visibleSize: ScreenPixelSize?) throws {
        let format = try EncodedVideoFormatDescription.make(
            codec: codec,
            configurationData: configurationData,
            visibleSize: visibleSize
        )
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.movieFragmentInterval = CMTime(seconds: Self.fragmentIntervalSeconds, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = false

        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: format.formatDescription
        )
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The video track could not take its compressed video input."
            )
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw Self.writerError(writer.error, fallback: "The video segment file could not be opened.")
        }
        // Every segment runs on the video's own clock (t = 0 is the video's start).
        writer.startSession(atSourceTime: .zero)

        self.visibleSize = format.visibleSize
        self.format = format
        self.writer = writer
        self.input = input
    }

    func write(_ sample: EncodedVideoSample) -> EncodedVideoSampleWrite {
        let buffer: CMSampleBuffer
        do {
            buffer = try makeSampleBuffer(sample)
        } catch {
            MediaLog.recording.debug("Video sample buffer could not be built; cause=\(error: error)")
            return .skipped
        }
        guard input.isReadyForMoreMediaData else { return .skipped }
        guard input.append(buffer) else {
            if writer.status == .failed {
                return .failed(Self.writerError(writer.error, fallback: "The video writer failed while recording."))
            }
            return .skipped
        }
        return .written
    }

    /// Closes the file after at least one written sample, its session ending at `endNanoseconds`.
    nonisolated(nonsending) func finish(endNanoseconds: UInt64) async -> TrailError? {
        guard writer.status == .writing else {
            // A failed writer already reported its error through `write`.
            writer.cancelWriting()
            return nil
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: Self.time(endNanoseconds))
        await writer.finishWriting()
        guard writer.status == .completed else {
            return Self.writerError(writer.error, fallback: "The video segment did not finish writing.")
        }
        return nil
    }

    /// Abandons a segment that never got a sample; the track removes the file.
    func cancel() {
        writer.cancelWriting()
    }

    private func makeSampleBuffer(_ sample: EncodedVideoSample) throws -> CMSampleBuffer {
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: sample.payload.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: sample.payload.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not allocate video sample block buffer.",
                details: [.init(key: "osStatus", value: String(status))]
            )
        }
        status = sample.payload.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return kCMBlockBufferBadCustomBlockSourceErr }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: sample.payload.count
            )
        }
        guard status == kCMBlockBufferNoErr else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not copy video sample bytes.",
                details: [.init(key: "osStatus", value: String(status))]
            )
        }

        var timing = CMSampleTimingInfo(
            duration: Self.time(sample.durationNanoseconds),
            presentationTimeStamp: Self.time(sample.presentationNanoseconds),
            decodeTimeStamp: .invalid
        )
        var sampleSize = sample.payload.count
        var sampleBuffer: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: format.formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not create video sample buffer.",
                details: [.init(key: "osStatus", value: String(status))]
            )
        }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: true
        ) as? [NSMutableDictionary], let first = attachments.first {
            first[kCMSampleAttachmentKey_NotSync] = sample.isKeyframe ? kCFBooleanFalse : kCFBooleanTrue
            first[kCMSampleAttachmentKey_DependsOnOthers] = sample.isKeyframe ? kCFBooleanFalse : kCFBooleanTrue
        }
        return sampleBuffer
    }

    private static func time(_ nanoseconds: UInt64) -> CMTime {
        CMTime(value: CMTimeValue(min(nanoseconds, UInt64(Int64.max))), timescale: 1_000_000_000)
    }

    private static func writerError(_ error: (any Error)?, fallback: String) -> TrailError {
        if let trail = error as? TrailError { return trail }
        let detail = error.map { [TrailErrorDetail(key: "cause", value: $0.localizedDescription)] } ?? []
        return TrailError(code: .hostTransportUnavailable, message: fallback, details: detail)
    }
}
#endif
