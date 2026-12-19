import CoreGraphics
import Testing
@testable import TrailMedia

@Suite("VideoBitRate.average")
struct VideoBitRateTests {
    private let square = CGSize(width: 1_000, height: 1_000)
    private let small = CGSize(width: 480, height: 320)

    @Test("Original keeps the existing floor and per-pixel rate in each layout", arguments: [
        (VideoBitRate.Layout.screen, 2_000_000, 6_220_800),
        (.framed, 4_000_000, 6_220_800),
        (.preview, 800_000, 2_073_600),
    ])
    func original(layout: VideoBitRate.Layout, minimum: Int, fullHD: Int) {
        #expect(VideoBitRate.original.average(
            canvas: small, codec: .hevc, layout: layout, seconds: 60, sourceBytes: 1
        ) == minimum)
        #expect(VideoBitRate.original.average(
            canvas: CGSize(width: 1_080, height: 1_920), codec: .h264, layout: layout, seconds: 1, sourceBytes: .max
        ) == fullHD)
    }

    private struct Trimmed: VideoTimeMapping {
        let outputDuration: UInt64
        func outputTime(_ source: UInt64) -> UInt64? { source <= outputDuration ? source : nil }
        func sourceTime(_ output: UInt64) -> UInt64? { output <= outputDuration ? output : nil }
    }

    @Test("Shortening playback leaves the compact encoding budget on the source clock", arguments: [
        UInt64(5_000_000_000), 10_760_000_000, 14_000_000_000,
    ])
    func encodingDuration(output: UInt64) {
        let map = Trimmed(outputDuration: output)
        let timing = VideoExportTiming(map: map, bitRate: .compact, recordedDuration: 14_000_000_000)
        #expect(timing.outputDuration == output)
        #expect(timing.encodingSeconds(duration: map.outputDuration) == 14.0)
    }

    @Test("Without a recorded duration the encoder uses the supplied duration")
    func fallbackDuration() {
        let timing = VideoExportTiming(map: Trimmed(outputDuration: 5_000_000_000), bitRate: .compact)
        #expect(timing.encodingSeconds(duration: 6_250_000_000) == 6.25)
    }

    @Test("Compact uses the source video rate and codec in both layouts", arguments: [
        (VideoCodec.hevc, 480_000),
        (.h264, 640_000),
    ])
    func budget(codec: VideoCodec, expected: Int) {
        #expect(VideoBitRate.compact.average(
            canvas: square, codec: codec, layout: .screen, seconds: 10, sourceBytes: 1_000_000
        ) == expected)
        #expect(VideoBitRate.compact.average(
            canvas: square, codec: codec, layout: .framed, seconds: 10, sourceBytes: 2_000_000
        ) == 2 * expected)
    }

    @Test("Sparse recordings retain a floor for detail at each resolution", arguments: [
        (VideoCodec.hevc, 96_000, 180_000),
        (.h264, 128_000, 240_000),
    ])
    func sparse(codec: VideoCodec, minimum: Int, scaled: Int) {
        #expect(VideoBitRate.compact.average(
            canvas: small, codec: codec, layout: .screen, seconds: 60, sourceBytes: 1
        ) == minimum)
        #expect(VideoBitRate.compact.average(
            canvas: square, codec: codec, layout: .framed, seconds: 60, sourceBytes: 1
        ) == scaled)
    }

    @Test("Fractional bits truncate between the compact floor and ceiling", arguments: [
        (19_999 as UInt64, 96_000),
        (20_000, 96_000),
        (20_001, 96_004),
        (124_999, 599_995),
        (125_000, 600_000),
        (125_001, 600_000),
    ])
    func rounding(bytes: UInt64, expected: Int) {
        #expect(VideoBitRate.compact.average(
            canvas: small, codec: .hevc, layout: .screen, seconds: 1, sourceBytes: bytes
        ) == expected)
    }

    @Test("An extreme source rate stays within the codec and layout ceilings", arguments: [
        (VideoCodec.hevc, 9_420_800),
        (.h264, 13_516_800),
    ])
    func ceiling(codec: VideoCodec, expected: Int) {
        #expect(VideoBitRate.compact.average(
            canvas: CGSize(width: 8_192, height: 8_192), codec: codec, layout: .framed,
            seconds: .leastNonzeroMagnitude, sourceBytes: .max
        ) == expected)
        #expect(VideoBitRate.compact.average(
            canvas: square, codec: codec, layout: .preview, seconds: 1, sourceBytes: .max
        ) == 1_000_000)
    }

    @Test("Unknown segment sizes use the profile ceiling", arguments: [UInt64?.none, 0])
    func unknownSize(bytes: UInt64?) {
        #expect(VideoBitRate.original.average(
            canvas: square, codec: .hevc, layout: .framed, seconds: 10, sourceBytes: bytes
        ) == 4_000_000)
        #expect(VideoBitRate.compact.average(
            canvas: square, codec: .h264, layout: .screen, seconds: 10, sourceBytes: bytes
        ) == 1_650_000)
    }

    @Test("Missing or invalid source duration uses the compact ceiling", arguments: [
        Double.zero, -1, .nan, .infinity, -.infinity,
    ])
    func invalidDuration(seconds: Double) {
        #expect(VideoBitRate.compact.average(
            canvas: square, codec: .hevc, layout: .screen, seconds: seconds, sourceBytes: 1
        ) == 1_150_000)
    }
}
