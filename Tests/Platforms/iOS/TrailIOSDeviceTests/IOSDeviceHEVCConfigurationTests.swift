import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import Testing
@testable import TrailIOSDevice
import TrailRuntime
import VideoToolbox

@Suite("HEVC configuration (hvcC and visible geometry) of the iPhone stream (I1-d)", .timeLimit(.minutes(1)))
struct IOSDeviceHEVCConfigurationTests {
    private struct Sets: Sendable {
        let vps: Data
        let sps: Data
        let pps: Data
    }

    /// Valid parameter sets from a real HEVC encoder: one flat frame whose size is not a multiple of the
    /// coding block (650x362), so the SPS carries a conformance window like the iPhone's does.
    private static func encodedParameterSets(width: Int, height: Int) -> Sets? {
        var session: VTCompressionSession?
        guard VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        ) == noErr, let session else { return nil }
        defer { VTCompressionSessionInvalidate(session) }

        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { return nil }

        let captured = Mutex<Sets?>(nil)
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: .zero,
            duration: .invalid,
            frameProperties: nil,
            infoFlagsOut: nil
        ) { _, _, sampleBuffer in
            guard let sampleBuffer, let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
            var sets: [Data] = []
            for index in 0 ..< 3 {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                ) == noErr, let pointer else { return }
                sets.append(Data(bytes: pointer, count: size))
            }
            captured.withLock { $0 = Sets(vps: sets[0], sps: sets[1], pps: sets[2]) }
        }
        guard status == noErr else { return nil }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return captured.withLock { $0 }
    }

    @Test("CoreMedia builds the hvcC and the visible size from the encoder's parameter sets")
    func buildsHvcCFromParameterSets() throws {
        let sets = try #require(Self.encodedParameterSets(width: 650, height: 362), "no HEVC encoder available")
        let configuration = try IOSDeviceHEVCConfiguration(vps: sets.vps, sps: sets.sps, pps: sets.pps)
        // HEVCDecoderConfigurationRecord: configurationVersion 1, 23 fixed bytes before the arrays.
        #expect(configuration.hvcC.first == 1)
        #expect(configuration.hvcC.count > 23)
        // The visible picture, not the padded coded one (656x368).
        #expect(configuration.visiblePixels == IOSDevicePixelSize(width: 650, height: 362))
    }

    @Test("The size the sender computed from the conformance window wins over CoreMedia's")
    func senderSizeWins() throws {
        let sets = try #require(Self.encodedParameterSets(width: 650, height: 362), "no HEVC encoder available")
        let configuration = try IOSDeviceHEVCConfiguration(
            vps: sets.vps,
            sps: sets.sps,
            pps: sets.pps,
            visiblePixels: IOSDevicePixelSize(width: 1206, height: 2622)
        )
        #expect(configuration.visiblePixels == IOSDevicePixelSize(width: 1206, height: 2622))
    }

    @Test("Parameter sets CoreMedia cannot read are refused")
    func refusesGarbage() {
        #expect(throws: TrailError.self) {
            try IOSDeviceHEVCConfiguration(vps: Data([1, 2]), sps: Data([3, 4]), pps: Data([5, 6]))
        }
        #expect(throws: TrailError.self) {
            try IOSDeviceHEVCConfiguration(vps: Data(), sps: Data([3]), pps: Data([5]))
        }
    }
}
