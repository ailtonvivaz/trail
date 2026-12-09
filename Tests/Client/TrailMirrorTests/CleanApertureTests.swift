import CoreMedia
import Foundation
import Testing
@testable import TrailMirror

@Suite("Clean aperture over a padded coded picture (physical iPhone HEVC)")
struct CleanApertureTests {
    private static func description(width: Int32, height: Int32) throws -> CMVideoFormatDescription {
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_HEVC,
            width: width,
            height: height,
            extensions: nil,
            formatDescriptionOut: &description
        )
        #expect(status == noErr)
        return try #require(description)
    }

    @Test("The visible top-left region of a padded picture becomes the clean aperture")
    func cropsTheTopLeftRegion() throws {
        let padded = try Self.description(width: 1_216, height: 2_656)
        let cropped = try #require(try VideoSampleBufferAssembler.withCleanAperture(
            padded,
            visible: CGSize(width: 1_206, height: 2_622)
        ))
        let dimensions = CMVideoFormatDescriptionGetDimensions(cropped)
        #expect(dimensions.width == 1_216 && dimensions.height == 2_656, "the coded size is unchanged")
        let aperture = CMVideoFormatDescriptionGetCleanAperture(cropped, originIsAtTopLeft: true)
        #expect(aperture == CGRect(x: 0, y: 0, width: 1_206, height: 2_622))
        #expect(CMFormatDescriptionGetMediaSubType(cropped) == kCMVideoCodecType_HEVC)
    }

    @Test("No aperture when the picture already is the screen, or is smaller or turned")
    func leavesOtherPicturesAlone() throws {
        let exact = try Self.description(width: 1_290, height: 2_796)
        #expect(try VideoSampleBufferAssembler.withCleanAperture(exact, visible: CGSize(width: 1_290, height: 2_796)) == nil)
        #expect(try VideoSampleBufferAssembler.withCleanAperture(exact, visible: CGSize(width: 2_796, height: 1_290)) == nil)
        let scaled = try Self.description(width: 720, height: 1_600)
        #expect(try VideoSampleBufferAssembler.withCleanAperture(scaled, visible: CGSize(width: 1_080, height: 2_400)) == nil)
    }
}
