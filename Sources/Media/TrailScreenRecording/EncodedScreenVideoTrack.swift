import Foundation

#if canImport(AVFoundation)
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import TrailRuntime

/// Parses AVCC (`avcC` for H.264) and HVCC (`hvcC` for HEVC) decoder configuration records into
/// CoreMedia format descriptions and validates AVCC length-prefixed access-unit payloads.
///
/// Shared by physical iOS (HEVC) and physical Android (H.264) screen video recording so neither
/// provider duplicates bitstream framing or clean-aperture math.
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
        let parsed: (parameterSets: [Data], headerLength: Int)
        switch codec {
        case .h264:
            parsed = try parseAVCC(configurationData)
        case .hevc:
            parsed = try parseHVCC(configurationData)
        }

        let allocated: [UnsafeMutablePointer<UInt8>] = parsed.parameterSets.map { set in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            set.copyBytes(to: pointer, count: set.count)
            return pointer
        }
        defer { allocated.forEach { $0.deallocate() } }

        let pointers = allocated.map { UnsafePointer($0) }
        let sizes = parsed.parameterSets.map(\.count)
        var description: CMFormatDescription?
        let status = pointers.withUnsafeBufferPointer { pointerBuffer in
            sizes.withUnsafeBufferPointer { sizeBuffer in
                switch codec {
                case .h264:
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parsed.parameterSets.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        nalUnitHeaderLength: Int32(parsed.headerLength),
                        formatDescriptionOut: &description
                    )
                case .hevc:
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parsed.parameterSets.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        nalUnitHeaderLength: Int32(parsed.headerLength),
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
            nalUnitHeaderLength: parsed.headerLength,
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

    package static func containsOnlyBoundedNALUnits(_ payload: Data, headerLength: Int) -> Bool {
        guard !payload.isEmpty, [1, 2, 4].contains(headerLength) else { return false }
        let bytes = [UInt8](payload)
        var cursor = 0
        var count = 0
        while cursor < bytes.count {
            guard cursor + headerLength <= bytes.count else { return false }
            var length = 0
            for index in 0 ..< headerLength {
                length = (length << 8) | Int(bytes[cursor + index])
            }
            cursor += headerLength
            guard length > 0, cursor + length <= bytes.count else { return false }
            cursor += length
            count += 1
        }
        return count > 0 && cursor == bytes.count
    }

    private static func parseAVCC(_ data: Data) throws -> (parameterSets: [Data], headerLength: Int) {
        let bytes = [UInt8](data)
        guard bytes.count >= 7,
              bytes[0] == 1,
              bytes[4] & 0b1111_1100 == 0b1111_1100,
              bytes[5] & 0b1110_0000 == 0b1110_0000
        else {
            throw invalidConfig("Invalid H.264 avcC decoder configuration record.")
        }
        let headerLength = Int(bytes[4] & 0b0000_0011) + 1
        guard headerLength == 1 || headerLength == 2 || headerLength == 4 else {
            throw invalidConfig("Unsupported H.264 NAL length size.")
        }
        var cursor = 6
        let spsCount = Int(bytes[5] & 0b0001_1111)
        guard spsCount > 0 else { throw invalidConfig("H.264 avcC record is missing SPS.") }
        var sets: [Data] = []
        for _ in 0 ..< spsCount {
            let set = try readLengthPrefixed(bytes, cursor: &cursor)
            guard set.first.map({ $0 & 0x1f }) == 7 else {
                throw invalidConfig("H.264 avcC record contains a non-SPS unit in the SPS list.")
            }
            sets.append(set)
        }
        guard cursor < bytes.count else { throw invalidConfig("H.264 avcC record is truncated before PPS.") }
        let ppsCount = Int(bytes[cursor])
        cursor += 1
        guard ppsCount > 0 else { throw invalidConfig("H.264 avcC record is missing PPS.") }
        for _ in 0 ..< ppsCount {
            let set = try readLengthPrefixed(bytes, cursor: &cursor)
            guard set.first.map({ $0 & 0x1f }) == 8 else {
                throw invalidConfig("H.264 avcC record contains a non-PPS unit in the PPS list.")
            }
            sets.append(set)
        }
        return (sets, headerLength)
    }

    private static func parseHVCC(_ data: Data) throws -> (parameterSets: [Data], headerLength: Int) {
        let vpsType: UInt8 = 32
        let spsType: UInt8 = 33
        let ppsType: UInt8 = 34
        let bytes = [UInt8](data)
        guard bytes.count >= 23, bytes[0] == 1 else {
            throw invalidConfig("Invalid HEVC hvcC decoder configuration record.")
        }
        let headerLength = Int(bytes[21] & 0b0000_0011) + 1
        guard headerLength == 1 || headerLength == 2 || headerLength == 4 else {
            throw invalidConfig("Unsupported HEVC NAL length size.")
        }
        var vps: [Data] = []
        var sps: [Data] = []
        var pps: [Data] = []
        var cursor = 23
        for _ in 0 ..< Int(bytes[22]) {
            guard cursor + 3 <= bytes.count else {
                throw invalidConfig("HEVC hvcC record is truncated in NAL array header.")
            }
            let arrayType = bytes[cursor] & 0b0011_1111
            let count = Int(bytes[cursor + 1]) << 8 | Int(bytes[cursor + 2])
            cursor += 3
            for _ in 0 ..< count {
                let nal = try readLengthPrefixed(bytes, cursor: &cursor)
                guard nal.count >= 2 else {
                    throw invalidConfig("HEVC hvcC parameter set is truncated.")
                }
                guard arrayType == vpsType || arrayType == spsType || arrayType == ppsType else { continue }
                guard (nal[nal.startIndex] >> 1) & 0b0011_1111 == arrayType else {
                    throw invalidConfig("HEVC hvcC parameter set NAL type does not match its array.")
                }
                switch arrayType {
                case vpsType: vps.append(nal)
                case spsType: sps.append(nal)
                default: pps.append(nal)
                }
            }
        }
        guard !vps.isEmpty, !sps.isEmpty, !pps.isEmpty else {
            throw invalidConfig("HEVC hvcC record is missing VPS, SPS or PPS.")
        }
        return (vps + sps + pps, headerLength)
    }

    private static func readLengthPrefixed(_ bytes: [UInt8], cursor: inout Int) throws -> Data {
        guard cursor + 2 <= bytes.count else { throw invalidConfig("Decoder configuration parameter set is truncated.") }
        let length = Int(bytes[cursor]) << 8 | Int(bytes[cursor + 1])
        cursor += 2
        guard length > 0, cursor + length <= bytes.count else {
            throw invalidConfig("Decoder configuration parameter set length is out of bounds.")
        }
        defer { cursor += length }
        return Data(bytes[cursor ..< cursor + length])
    }

    private static func invalidConfig(_ message: String) -> TrailError {
        TrailError(code: .protocolMismatch, message: message)
    }
}

/// Writes one passthrough H.264 or HEVC segment into a fragmented MP4 without decoding or
/// re-encoding: every access unit is written directly on the video's monotonic clock, with a
/// one-sample lookahead so each sample (including a still screen's lone keyframe) carries its
/// exact variable-frame-rate duration. With `stillness`, each unit is also decoded small to tell
/// when the picture changes (`EncodedPictureWatcher`).
///
/// Confined to its owning recorder actor; never accessed concurrently.
package final class EncodedScreenVideoTrack {
    package struct Statistics: Sendable, Hashable {
        package var writtenFrames: UInt64 = 0
        package var skippedFrames: UInt64 = 0
        package var writtenBytes: UInt64 = 0
    }

    private struct PendingSample {
        let payload: Data
        let isKeyframe: Bool
        let presentationTime: CMTime
    }

    static let fragmentIntervalSeconds = 1.0
    private static let minimumSampleDuration = CMTime(value: 1, timescale: 1_000)

    package let url: URL
    package let codec: ScreenStreamCodec
    package let visibleSize: ScreenPixelSize
    package let configurationData: Data
    private let startNanoseconds: UInt64
    private let format: EncodedVideoFormatDescription.Configured
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let stillness: ScreenVideoStillness?
    private let watcher: EncodedPictureWatcher?

    private var pending: PendingSample?
    private var lastAcceptedPresentation: CMTime = .invalid
    private var lastWrittenEnd: CMTime = .invalid
    private var statistics = Statistics()
    private var failedError: TrailError?
    private var finished = false

    package init(
        url: URL,
        codec: ScreenStreamCodec,
        configurationData: Data,
        visibleSize: ScreenPixelSize?,
        startNanoseconds: UInt64,
        stillness: ScreenVideoStillness? = nil
    ) throws {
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

        self.url = url
        self.codec = codec
        self.visibleSize = format.visibleSize
        self.configurationData = configurationData
        self.startNanoseconds = startNanoseconds
        self.format = format
        self.writer = writer
        self.input = input
        self.stillness = stillness
        watcher = stillness.map { EncodedPictureWatcher(formatDescription: format.formatDescription, stillness: $0) }
    }

    /// Admits one compressed AVCC access unit; flushes the previously held sample with its exact
    /// duration (`newPTS - previousPTS`). Returns any terminal writer error.
    @discardableResult
    package func append(payload: Data, isKeyframe: Bool, capturedAtMonotonicNanoseconds: UInt64) -> TrailError? {
        guard !finished else { return failedError }
        if let failedError { return failedError }
        let time = presentationTime(capturedAtMonotonicNanoseconds)
        guard EncodedVideoFormatDescription.containsOnlyBoundedNALUnits(
            payload,
            headerLength: format.nalUnitHeaderLength
        ) else {
            statistics.skippedFrames &+= 1
            stillness?.pictureChanged(at: UInt64(time.value))
            MediaLog.recording.debug("Skipped malformed AVCC access unit in video recording")
            return nil
        }

        guard !lastAcceptedPresentation.isValid || time > lastAcceptedPresentation else {
            statistics.skippedFrames &+= 1
            stillness?.pictureChanged(at: UInt64(time.value))
            return nil
        }
        if let watcher {
            do {
                watcher.watch(
                    try makeSampleBuffer(
                        PendingSample(payload: payload, isKeyframe: isKeyframe, presentationTime: time),
                        duration: .invalid
                    ),
                    at: UInt64(time.value)
                )
            } catch {
                stillness?.pictureChanged(at: UInt64(time.value))
                MediaLog.recording.debug("Picture watcher sample could not be built; cause=\(error: error)")
            }
        }

        if let previous = pending {
            let duration = max(Self.minimumSampleDuration, CMTimeSubtract(time, previous.presentationTime))
            if let error = write(previous, duration: duration) {
                return error
            }
        }
        pending = PendingSample(payload: payload, isKeyframe: isKeyframe, presentationTime: time)
        lastAcceptedPresentation = time
        return nil
    }

    /// Flushes the last held sample (giving it duration up to `stopNanoseconds`) and closes the
    /// fragmented MP4 cleanly.
    nonisolated(nonsending) package func finish(stopNanoseconds: UInt64) async -> Statistics {
        guard !finished else { return statistics }
        finished = true
        watcher?.finish()

        let stop = presentationTime(stopNanoseconds)
        if failedError == nil, let last = pending {
            pending = nil
            let duration = max(Self.minimumSampleDuration, CMTimeSubtract(stop, last.presentationTime))
            _ = write(last, duration: duration)
        } else {
            pending = nil
        }

        if writer.status == .writing {
            if statistics.writtenFrames > 0 {
                let end = lastWrittenEnd.isValid ? max(stop, lastWrittenEnd) : stop
                input.markAsFinished()
                writer.endSession(atSourceTime: end)
                await writer.finishWriting()
                if writer.status != .completed {
                    let error = Self.writerError(writer.error, fallback: "The video segment did not finish writing.")
                    failedError = failedError ?? error
                    MediaLog.recording.debug(
            "Encoded video segment did not close cleanly; file=\(self.url.lastPathComponent, privacy: .private) cause=\(error: error)"
                    )
                }
            } else {
                writer.cancelWriting()
                removePartialFile()
            }
        } else if writer.status == .failed || statistics.writtenFrames == 0 {
            writer.cancelWriting()
            if statistics.writtenFrames == 0 { removePartialFile() }
        }

        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?
            .uint64Value ?? 0
        statistics.writtenBytes = size
        return statistics
    }

    private func write(_ sample: PendingSample, duration: CMTime) -> TrailError? {
        let buffer: CMSampleBuffer
        do {
            buffer = try makeSampleBuffer(sample, duration: duration)
        } catch {
            statistics.skippedFrames &+= 1
            MediaLog.recording.debug("Video sample buffer could not be built; cause=\(error: error)")
            return nil
        }
        guard input.isReadyForMoreMediaData else {
            statistics.skippedFrames &+= 1
            return nil
        }
        guard input.append(buffer) else {
            statistics.skippedFrames &+= 1
            if writer.status == .failed {
                let error = Self.writerError(writer.error, fallback: "The video writer failed while recording.")
                failedError = error
                MediaLog.recording.debug("Encoded video writer failed; cause=\(error: error)")
                return error
            }
            return nil
        }
        statistics.writtenFrames &+= 1
        lastWrittenEnd = CMTimeAdd(sample.presentationTime, duration)
        return nil
    }

    private func makeSampleBuffer(_ sample: PendingSample, duration: CMTime) throws -> CMSampleBuffer {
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
            duration: duration,
            presentationTimeStamp: sample.presentationTime,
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

    private func presentationTime(_ nanoseconds: UInt64) -> CMTime {
        CMTime(
            value: CMTimeValue(min(nanoseconds &- min(nanoseconds, startNanoseconds), UInt64(Int64.max))),
            timescale: 1_000_000_000
        )
    }

    private func removePartialFile() {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            MediaLog.recording.debug(
            "Empty video segment file could not be removed; file=\(self.url.lastPathComponent, privacy: .private) cause=\(error: error)"
            )
        }
    }

    private static func writerError(_ error: (any Error)?, fallback: String) -> TrailError {
        if let trail = error as? TrailError { return trail }
        let detail = error.map { [TrailErrorDetail(key: "cause", value: $0.localizedDescription)] } ?? []
        return TrailError(code: .hostTransportUnavailable, message: fallback, details: detail)
    }
}
#endif
