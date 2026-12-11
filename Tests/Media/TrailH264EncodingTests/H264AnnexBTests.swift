import Foundation
import Testing
@testable import TrailH264Encoding

@Suite("H.264 Annex B to AVCC")
struct H264AnnexBTests {
    private let sps = Data([0x67, 0x4D, 0x40, 0x1F, 0xAA])
    private let pps = Data([0x68, 0xEE, 0x3C, 0x80])
    private let idr = Data([0x65, 0x88, 0x84, 0x00, 0x21])

    @Test("Start codes of three and four bytes split units; trailing zeros are not part of a unit")
    func splitsUnits() {
        let stream = Data([0, 0, 0, 1]) + sps + Data([0, 0, 1]) + pps + Data([0, 0, 0, 0, 1]) + idr
        #expect(H264AnnexB.nalUnits(in: stream) == [sps, pps, idr])
    }

    @Test("Parameter sets leave the payload, delimiters are dropped and slices get 4-byte lengths")
    func buildsAccessUnit() {
        let delimiter = Data([0x09, 0xF0])
        let stream = Data([0, 0, 0, 1]) + delimiter + Data([0, 0, 0, 1]) + sps + Data([0, 0, 0, 1]) + pps
            + Data([0, 0, 0, 1]) + idr
        let unit = H264AnnexB.accessUnit(from: stream)

        #expect(unit.sequenceParameterSets == [sps])
        #expect(unit.pictureParameterSets == [pps])
        #expect(unit.containsIDR)
        #expect(unit.payload == Data([0, 0, 0, UInt8(idr.count)]) + idr)
        #expect(H264AVCCAccessUnit.containsIDR(unit.payload, nalUnitHeaderLength: H264AnnexB.avccLengthSize))
    }

    @Test("A P slice is not an IDR")
    func predictedSlice() {
        let slice = Data([0x41, 0x9A, 0x02])
        let unit = H264AnnexB.accessUnit(from: Data([0, 0, 1]) + slice)
        #expect(!unit.containsIDR)
        #expect(unit.payload == Data([0, 0, 0, 3]) + slice)
    }

    @Test("The parameter sets form a Main-profile avcC record")
    func decoderConfiguration() throws {
        let record = try H264AVCCBuilder.decoderConfiguration(
            parameterSets: [sps, pps],
            nalUnitHeaderLength: H264AnnexB.avccLengthSize
        )
        #expect(Array(record.prefix(5)) == [1, 0x4D, 0x40, 0x1F, 0xFF])
    }
}
