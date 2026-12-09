@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox
@testable import TrailMirror

@Suite("HEVC stream")
struct HEVCStreamTests {
    // MARK: hvcC parser

    /// A synthetic HEVCDecoderConfigurationRecord: 22 fixed bytes (length size 4), `numOfArrays`,
    /// then the arrays. NAL types live in bits 1...6 of the first NAL byte.
    private static func record(
        arrays: [(type: UInt8, nals: [[UInt8]])],
        lengthSizeMinusOne: UInt8 = 3
    ) -> Data {
        var bytes = [UInt8](repeating: 0, count: 22)
        bytes[0] = 1
        bytes[21] = 0b1111_1100 | lengthSizeMinusOne
        bytes.append(UInt8(arrays.count))
        for array in arrays {
            bytes.append(0b1000_0000 | array.type)
            bytes.append(UInt8(array.nals.count >> 8))
            bytes.append(UInt8(array.nals.count & 0xff))
            for nal in array.nals {
                bytes.append(UInt8(nal.count >> 8))
                bytes.append(UInt8(nal.count & 0xff))
                bytes.append(contentsOf: nal)
            }
        }
        return Data(bytes)
    }

    private static let vps: [UInt8] = [32 << 1, 0x01, 0xAA]
    private static let sps: [UInt8] = [33 << 1, 0x01, 0xBB, 0xCC]
    private static let pps: [UInt8] = [34 << 1, 0x01, 0xDD]
    private static let sei: [UInt8] = [39 << 1, 0x01, 0xEE]

    @Test("Parses VPS, SPS and PPS out of an hvcC record and skips other arrays")
    func parsesHvcC() throws {
        let data = Self.record(arrays: [
            (HEVCHvccConfiguration.vpsType, [Self.vps]),
            (HEVCHvccConfiguration.spsType, [Self.sps]),
            (HEVCHvccConfiguration.ppsType, [Self.pps]),
            (39, [Self.sei]),
        ])
        let configuration = try HEVCHvccConfiguration(data: data)

        #expect(configuration.nalUnitHeaderLength == 4)
        #expect(configuration.parameterSets == [Data(Self.vps), Data(Self.sps), Data(Self.pps)])
    }

    @Test("Rejects truncated and incomplete hvcC")
    func rejectsMalformedHvcC() {
        let valid = Self.record(arrays: [
            (HEVCHvccConfiguration.vpsType, [Self.vps]),
            (HEVCHvccConfiguration.spsType, [Self.sps]),
            (HEVCHvccConfiguration.ppsType, [Self.pps]),
        ])
        #expect(throws: HEVCConfigurationError.truncated) {
            _ = try HEVCHvccConfiguration(data: Data([1, 0, 0]))
        }
        #expect(throws: HEVCConfigurationError.truncated) {
            _ = try HEVCHvccConfiguration(data: valid.prefix(valid.count - 1))
        }
        #expect(throws: HEVCConfigurationError.unsupportedVersion) {
            var wrongVersion = valid
            wrongVersion[wrongVersion.startIndex] = 2
            _ = try HEVCHvccConfiguration(data: wrongVersion)
        }
        #expect(throws: HEVCConfigurationError.missingPPS) {
            _ = try HEVCHvccConfiguration(data: Self.record(arrays: [
                (HEVCHvccConfiguration.vpsType, [Self.vps]),
                (HEVCHvccConfiguration.spsType, [Self.sps]),
            ]))
        }
        #expect(throws: HEVCConfigurationError.invalidParameterSet) {
            _ = try HEVCHvccConfiguration(data: Self.record(arrays: [
                (HEVCHvccConfiguration.vpsType, [Self.sps]),
                (HEVCHvccConfiguration.spsType, [Self.sps]),
                (HEVCHvccConfiguration.ppsType, [Self.pps]),
            ]))
        }
    }

    // MARK: VideoToolbox round trip

    @Test("A VideoToolbox HEVC keyframe decodes through the assembler and decoder")
    func hevcRoundTrip() throws {
        let width = 320
        let height = 240
        let encoded = try Self.encodeOneHEVCKeyframe(width: width, height: height)

        let assembler = VideoSampleBufferAssembler()
        try assembler.configure(with: encoded.hvcC, codec: .hevc)
        let compressed = try assembler.makeSampleBuffer(payload: encoded.payload, capturedAtNanoseconds: 1_000)
        let format = try #require(CMSampleBufferGetFormatDescription(compressed.sampleBuffer))
        #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC)

        let decoder = VideoFrameDecoder()
        let decoded = try decoder.decode(compressed)
        let image = try #require(decoded.pixelBuffer)
        #expect(CVPixelBufferGetWidth(image) == width)
        #expect(CVPixelBufferGetHeight(image) == height)
    }

    @Test("Decoder recreates its session when the HEVC format description changes (same codec, new dimensions)")
    func decoderFollowsHEVCFormatChange() throws {
        let hevc = try Self.encodeOneHEVCKeyframe(width: 320, height: 240)
        let assembler = VideoSampleBufferAssembler()
        let decoder = VideoFrameDecoder()

        try assembler.configure(with: hevc.hvcC, codec: .hevc)
        _ = try decoder.decode(try assembler.makeSampleBuffer(payload: hevc.payload, capturedAtNanoseconds: 1))

        // A second HEVC configuration of different dimensions: different format description.
        let other = try Self.encodeOneHEVCKeyframe(width: 192, height: 128)
        try assembler.configure(with: other.hvcC, codec: .hevc)
        let decoded = try decoder.decode(try assembler.makeSampleBuffer(payload: other.payload, capturedAtNanoseconds: 2))
        let image = try #require(decoded.pixelBuffer)
        #expect(CVPixelBufferGetWidth(image) == 192)
        #expect(CVPixelBufferGetHeight(image) == 128)
    }

    private struct EncodedKeyframe {
        let hvcC: Data
        let payload: Data
    }

    private final class EncodeResult: @unchecked Sendable {
        var sample: CMSampleBuffer?
        var status: OSStatus = noErr
    }

    private static func encodeOneHEVCKeyframe(width: Int, height: Int) throws -> EncodedKeyframe {
        var created: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        let session = try #require(createStatus == noErr ? created : nil)
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTCompressionSessionPrepareToEncodeFrames(session)

        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()] as CFDictionary,
            &pixelBuffer
        )
        let buffer = try #require(pixelBuffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
            for row in 0 ..< height {
                let line = base.advanced(by: row * rowBytes).assumingMemoryBound(to: UInt8.self)
                for column in 0 ..< width * 4 {
                    line[column] = UInt8(truncatingIfNeeded: row &+ column)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        let result = EncodeResult()
        let encodeStatus = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: buffer,
            presentationTimeStamp: .zero,
            duration: .invalid,
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
            infoFlagsOut: nil
        ) { status, _, sample in
            result.status = status
            result.sample = sample
        }
        #expect(encodeStatus == noErr)
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        #expect(result.status == noErr)

        let sample = try #require(result.sample)
        let format = try #require(CMSampleBufferGetFormatDescription(sample))
        let atoms = try #require(CMFormatDescriptionGetExtension(
            format,
            extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        ) as? [String: Any])
        let hvcC = try #require(atoms["hvcC"] as? Data)

        let block = try #require(CMSampleBufferGetDataBuffer(sample))
        var payload = Data(count: CMBlockBufferGetDataLength(block))
        let copyStatus = payload.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(
                block,
                atOffset: 0,
                dataLength: bytes.count,
                destination: bytes.baseAddress!
            )
        }
        #expect(copyStatus == kCMBlockBufferNoErr)
        return EncodedKeyframe(hvcC: hvcC, payload: payload)
    }
}
