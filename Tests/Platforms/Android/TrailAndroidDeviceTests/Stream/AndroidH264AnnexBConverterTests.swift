import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidDevice

@Suite("Android H.264 Annex-B to AVCC conversion")
struct AndroidH264AnnexBConverterTests {
    @Test("SPS and PPS become one four-byte-length avcC decoder configuration")
    func decoderConfiguration() throws {
        let sps: [UInt8] = [0x67, 0x42, 0x00, 0x1E, 0x80]
        let pps: [UInt8] = [0x68, 0xCE, 0x06, 0xE2]
        let annexB = Data([0, 0, 0, 1] + sps + [0, 0, 1] + pps)

        let converted = try AndroidH264AnnexBConverter().convert(
            kind: .configuration,
            payload: annexB
        )

        #expect(converted == Data([
            1, 0x42, 0x00, 0x1E, 0xFF, 0xE1,
            0, 5,
        ] + sps + [
            1, 0, 4,
        ] + pps))
    }

    @Test(
        "Extended-profile configuration carries the required chroma and bit-depth fields",
        arguments: [44, 83, 86, 100, 110, 118, 122, 128, 134, 135, 138, 139, 144, 244]
            .map(UInt8.init)
    )
    func highProfileDecoderConfiguration(profile: UInt8) throws {
        // After profile/compatibility/level: seq_parameter_set_id=0, chroma_format_idc=1,
        // bit_depth_luma_minus8=0 and bit_depth_chroma_minus8=0.
        let sps: [UInt8] = [0x67, profile, 0x00, 0x1F, 0xAC]
        let pps: [UInt8] = [0x68, 0x80]
        let annexB = Data([0, 0, 0, 1] + sps + [0, 0, 0, 1] + pps)

        let converted = try AndroidH264AnnexBConverter().convert(
            kind: .configuration,
            payload: annexB
        )

        #expect(Array(converted.suffix(4)) == [0xFD, 0xF8, 0xF8, 0])
    }

    @Test("An emulation prevention byte ends the zero run (H.264 7.4.1)")
    func emulationPreventionResetsZeroRun() throws {
        let converter = AndroidH264AnnexBConverter()
        // `00 00 03 00 03`: the first 03 is emulation prevention, the second is data.
        #expect(try converter.makeRBSP(from: Data([0, 0, 3, 0, 3])[...]) == [0, 0, 0, 3])
        #expect(try converter.makeRBSP(from: Data([1, 0, 0, 3, 0, 0, 3, 2])[...]) == [1, 0, 0, 0, 0, 2])
    }

    @Test("A High-profile SPS holding 00 00 03 00 03 after its fields still converts")
    func sequenceParameterSetWithEscapedZeroRuns() throws {
        // After level: sps_id=0, chroma_format_idc=1, bit depths 0/0 (0xAC), then trailing bytes
        // `00 00 03 00 03 80` whose second 03 is data, not another escape.
        let sps: [UInt8] = [0x67, 0x64, 0x00, 0x1F, 0xAC, 0x00, 0x00, 0x03, 0x00, 0x03, 0x80]
        let pps: [UInt8] = [0x68, 0x80]
        let annexB = Data([0, 0, 0, 1] + sps + [0, 0, 0, 1] + pps)

        let converted = try AndroidH264AnnexBConverter().convert(kind: .configuration, payload: annexB)

        #expect(Array(converted.suffix(4)) == [0xFD, 0xF8, 0xF8, 0])
        #expect(converted.range(of: Data(sps)) != nil)
    }

    @Test("SEI and IDR NALs remain ordered in one AVCC access unit")
    func multipleNALAccessUnit() throws {
        let sei: [UInt8] = [0x06, 0x05, 0xFF]
        let idr: [UInt8] = [0x65, 0x88, 0x84]
        let annexB = Data([0, 0, 1] + sei + [0, 0, 0, 1] + idr + [0, 0])

        let converted = try AndroidH264AnnexBConverter().convert(
            kind: .keyframe,
            payload: annexB
        )

        #expect(converted == Data([0, 0, 0, 3] + sei + [0, 0, 0, 3] + idr))
    }

    @Test("Configuration rejects a missing parameter-set half")
    func missingParameterSets() {
        let spsOnly = Data([0, 0, 0, 1, 0x67, 0x42, 0, 0x1E, 0x80])
        let ppsOnly = Data([0, 0, 1, 0x68, 0x80])
        let converter = AndroidH264AnnexBConverter()

        #expect(throws: AndroidH264AnnexBConversionError.missingPictureParameterSet) {
            try converter.convert(kind: .configuration, payload: spsOnly)
        }
        #expect(throws: AndroidH264AnnexBConversionError.missingSequenceParameterSet) {
            try converter.convert(kind: .configuration, payload: ppsOnly)
        }
    }

    @Test("Configuration rejects SPS extension NALs instead of silently dropping them")
    func unsupportedSequenceParameterSetExtension() {
        let payload = Data([
            0, 0, 1, 0x67, 0x64, 0, 0x1F, 0xAC,
            0, 0, 1, 0x68, 0x80,
            0, 0, 1, 0x6D, 0x80,
        ])

        #expect(
            throws: AndroidH264AnnexBConversionError.unexpectedConfigurationNALUnit(type: 13)
        ) {
            try AndroidH264AnnexBConverter().convert(kind: .configuration, payload: payload)
        }
    }

    @Test("Extended profile rejects unsupported bit depth")
    func unsupportedBitDepth() {
        let payload = Data([
            0, 0, 1, 0x67, 0x64, 0, 0x1F, 0xA3, 0x40,
            0, 0, 1, 0x68, 0x80,
        ])

        #expect(throws: AndroidH264AnnexBConversionError.malformedSequenceParameterSet) {
            try AndroidH264AnnexBConverter().convert(kind: .configuration, payload: payload)
        }
    }

    @Test("Malformed or truncated Annex-B units fail closed")
    func malformedUnits() {
        let converter = AndroidH264AnnexBConverter()

        #expect(throws: AndroidH264AnnexBConversionError.emptyPayload) {
            try converter.convert(kind: .delta, payload: Data())
        }
        #expect(throws: AndroidH264AnnexBConversionError.missingStartCode) {
            try converter.convert(kind: .delta, payload: Data([0x41, 0x80]))
        }
        #expect(throws: AndroidH264AnnexBConversionError.emptyNALUnit) {
            try converter.convert(kind: .delta, payload: Data([0, 0, 1]))
        }
        #expect(throws: AndroidH264AnnexBConversionError.emptyNALUnit) {
            try converter.convert(kind: .delta, payload: Data([0, 0, 1, 0x41, 0x80, 0, 0, 1]))
        }
        #expect(throws: AndroidH264AnnexBConversionError.truncatedNALUnit(type: 1)) {
            try converter.convert(kind: .delta, payload: Data([0, 0, 1, 0x41]))
        }
    }

    @Test("Input and AVCC expansion remain within the configured bound")
    func boundedOutput() {
        let converter = AndroidH264AnnexBConverter(maximumOutputBytes: 11)
        let expandingPayload = Data([
            0, 0, 1, 0x41, 0x80,
            0, 0, 1, 0x41, 0x80,
        ])

        #expect(
            throws: AndroidH264AnnexBConversionError.outputTooLarge(attempted: 12, limit: 11)
        ) {
            try converter.convert(kind: .delta, payload: expandingPayload)
        }
        #expect(
            throws: AndroidH264AnnexBConversionError.outputTooLarge(attempted: 12, limit: 11)
        ) {
            try converter.convert(kind: .delta, payload: Data(repeating: 0, count: 12))
        }
    }
}
