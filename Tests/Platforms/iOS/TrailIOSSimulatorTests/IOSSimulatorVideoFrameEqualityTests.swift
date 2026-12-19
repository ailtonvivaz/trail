import CoreVideo
import Foundation
import Testing
@testable import TrailIOSSimulator

@Suite("Simulator video frame equality")
struct IOSSimulatorVideoFrameEqualityTests {
    @Test("Only visible pixels count, even when the rows have different padding")
    func padding() throws {
        let first = try Self.frame(alignment: 32, padding: 0)
        let second = try Self.frame(alignment: 128, padding: 255)
        #expect(IOSSimulatorVideoTrack.identicalPixels(first, second))
    }

    @Test("A difference in the last visible byte of either plane breaks equality", arguments: [0, 1])
    func lastByte(plane: Int) throws {
        let first = try Self.frame()
        let second = try Self.frame(changedPlane: plane)
        #expect(!IOSSimulatorVideoTrack.identicalPixels(first, second))
    }

    @Test("A different shape or pixel range cannot corroborate a still picture")
    func incompatible() throws {
        let first = try Self.frame()
        let wider = try Self.frame(width: 20)
        let full = try Self.frame(format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        #expect(!IOSSimulatorVideoTrack.identicalPixels(first, wider))
        #expect(!IOSSimulatorVideoTrack.identicalPixels(first, full))
    }

    private static func frame(
        width: Int = 18, format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        alignment: Int = 64, padding: Int32 = 0, changedPlane: Int? = nil
    ) throws -> CVPixelBuffer {
        let attributes = [kCVPixelBufferBytesPerRowAlignmentKey: alignment] as CFDictionary
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, 8, format, attributes, &buffer)
        try #require(status == kCVReturnSuccess)
        let frame = try #require(buffer)
        try #require(CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        for plane in 0..<2 {
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(frame, plane))
            let stride = CVPixelBufferGetBytesPerRowOfPlane(frame, plane)
            let rows = CVPixelBufferGetHeightOfPlane(frame, plane)
            try #require(stride > width && rows > 0)
            for row in 0..<rows {
                let start = base.advanced(by: row * stride)
                memset(start, 128, width)
                memset(start.advanced(by: width), padding, stride - width)
            }
            if plane == changedPlane {
                base.storeBytes(of: UInt8(129), toByteOffset: (rows - 1) * stride + width - 1, as: UInt8.self)
            }
        }
        return frame
    }
}
