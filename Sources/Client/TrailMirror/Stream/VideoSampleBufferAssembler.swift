@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import TrailClient

public enum VideoSampleBufferError: Error, Equatable, Sendable {
    case missingConfiguration
    case invalidNALPayload
    case formatDescription(OSStatus)
    case blockBuffer(OSStatus)
    case sampleBuffer(OSStatus)
}

public final class VideoSampleBufferBox: @unchecked Sendable {
    public let sampleBuffer: CMSampleBuffer
    /// The decoded image, present when the pipeline decodes for a pixel consumer.
    public let pixelBuffer: CVPixelBuffer?

    public init(_ sampleBuffer: CMSampleBuffer, pixelBuffer: CVPixelBuffer? = nil) {
        self.sampleBuffer = sampleBuffer
        self.pixelBuffer = pixelBuffer
    }
}

public final class VideoSampleBufferAssembler {
    public init() {}

    private var formatDescription: CMVideoFormatDescription?
    private var nalUnitHeaderLength: Int?

    public func reset() {
        formatDescription = nil
        nalUnitHeaderLength = nil
    }

    /// Builds the format description from the configuration chunk: avcC for H.264, hvcC for HEVC.
    /// `visibleSize` is the screen the chunk's geometry declares: when the coded picture is larger
    /// (a physical iPhone pads 1206x2622 to 1216x2656, padding at the right and bottom, no
    /// conformance window in the SPS), the description carries a clean aperture over the top-left
    /// visible region, which the display layer and the decoder's image honor. No pixels copied.
    public func configure(with data: Data, codec: ScreenStreamCodec, visibleSize: CGSize? = nil) throws {
        let parameterSets: [Data]
        let headerLength: Int
        switch codec {
        case .h264:
            let configuration = try H264AVCCConfiguration(data: data)
            parameterSets = configuration.parameterSets
            headerLength = configuration.nalUnitHeaderLength
        case .hevc:
            let configuration = try HEVCHvccConfiguration(data: data)
            parameterSets = configuration.parameterSets
            headerLength = configuration.nalUnitHeaderLength
        }
        let allocated: [UnsafeMutablePointer<UInt8>] = parameterSets.map { parameterSet in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: parameterSet.count)
            parameterSet.copyBytes(to: pointer, count: parameterSet.count)
            return pointer
        }
        defer { allocated.forEach { $0.deallocate() } }

        let pointers = allocated.map { UnsafePointer($0) }
        let sizes = parameterSets.map(\.count)
        var description: CMFormatDescription?
        let status = pointers.withUnsafeBufferPointer { pointerBuffer in
            sizes.withUnsafeBufferPointer { sizeBuffer in
                switch codec {
                case .h264:
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parameterSets.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        nalUnitHeaderLength: Int32(headerLength),
                        formatDescriptionOut: &description
                    )
                case .hevc:
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parameterSets.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        nalUnitHeaderLength: Int32(headerLength),
                        extensions: nil,
                        formatDescriptionOut: &description
                    )
                }
            }
        }
        guard status == noErr, var description else {
            throw VideoSampleBufferError.formatDescription(status)
        }
        if let visibleSize, let cropped = try Self.withCleanAperture(description, visible: visibleSize) {
            description = cropped
        }
        formatDescription = description
        nalUnitHeaderLength = headerLength
    }

    /// The same description with a clean aperture over the top-left `visible` region, or nil when
    /// the coded picture already is the visible size (or smaller: nothing to crop).
    public static func withCleanAperture(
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
        // Offsets are from the coded picture's center to the aperture's center; the visible region
        // starts at the top-left corner, so its center sits left of and above the picture's.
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
            throw VideoSampleBufferError.formatDescription(status)
        }
        return cropped
    }

    public func makeSampleBuffer(
        payload: Data,
        capturedAtNanoseconds: UInt64
    ) throws -> VideoSampleBufferBox {
        guard let formatDescription, let nalUnitHeaderLength else {
            throw VideoSampleBufferError.missingConfiguration
        }
        guard Self.containsOnlyBoundedNALUnits(payload, headerLength: nalUnitHeaderLength) else {
            throw VideoSampleBufferError.invalidNALPayload
        }

        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: payload.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else {
            throw VideoSampleBufferError.blockBuffer(status)
        }
        status = payload.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return kCMBlockBufferBadCustomBlockSourceErr }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: payload.count
            )
        }
        guard status == kCMBlockBufferNoErr else {
            throw VideoSampleBufferError.blockBuffer(status)
        }

        let timestamp = CMTime(
            value: CMTimeValue(min(capturedAtNanoseconds, UInt64(Int64.max))),
            timescale: 1_000_000_000
        )
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: timestamp,
            decodeTimeStamp: .invalid
        )
        var sampleSize = payload.count
        var sampleBuffer: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw VideoSampleBufferError.sampleBuffer(status)
        }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: true
        ) as? [NSMutableDictionary], let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return VideoSampleBufferBox(sampleBuffer)
    }

    public static func containsOnlyBoundedNALUnits(_ payload: Data, headerLength: Int) -> Bool {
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
}
