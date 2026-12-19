import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient capture export wire")
struct TrailClientCaptureExportWireTests {
    @Test("The default request leaves timing and encoding unset")
    func original() {
        let request = OpenAPIWireClient.wireCaptureExportRequest(.id("example"), options: .init())
        #expect(request == Components.Schemas.CaptureExportRequest(captureId: "example"))
    }

    @Test("All video options use the source clock", arguments: CaptureExportMode.allCases)
    func options(mode: CaptureExportMode) throws {
        let request = OpenAPIWireClient.wireCaptureExportRequest(.path("/tmp/example.trailcapture"), options: .init(
            framed: false, captions: false, mode: mode,
            confirmedPauses: [.init(startMilliseconds: 0, endMilliseconds: 20_000)],
            restored: [.init(startMilliseconds: 500, endMilliseconds: 800)],
            failures: [30_000], minimumPauseMilliseconds: 4_000, contextMilliseconds: 900,
            beforeFailureMilliseconds: 6_000, compact: true, sensitivity: .strict
        ))
        let wireMode = try #require(Components.Schemas.CaptureExportMode(rawValue: mode.rawValue))
        let expected = Components.Schemas.CaptureExportRequest(
            path: "/tmp/example.trailcapture", framed: false, captions: false, mode: wireMode,
            confirmedPauses: [.init(startMilliseconds: 0, endMilliseconds: 20_000)],
            restored: [.init(startMilliseconds: 500, endMilliseconds: 800)],
            failures: [30_000], minimumPauseMilliseconds: 4_000, contextMilliseconds: 900,
            beforeFailureMilliseconds: 6_000, compact: true, sensitivity: .strict
        )
        #expect(request == expected)
    }

    @Test("A cut and a speed change share the same cumulative time offset")
    func response() throws {
        let data = Data("""
        {"captureId":"example","kind":"video","path":"/tmp/example.mp4","width":640,"height":480,
         "sourceByteCount":300000,"allocatedByteCount":200704,"sourceDurationMilliseconds":13000,
         "byteCount":200000,"durationMilliseconds":9500,"edits":[
            {"sourceStartMilliseconds":500,"sourceEndMilliseconds":2500,"outputStartMilliseconds":500,"outputEndMilliseconds":500},
            {"sourceStartMilliseconds":7000,"sourceEndMilliseconds":9000,"outputStartMilliseconds":5000,"outputEndMilliseconds":5500}
         ]}
        """.utf8)
        let wire = try JSONDecoder().decode(Components.Schemas.CaptureExport.self, from: data)
        let mapped = try GeneratedModelMapper.captureExport(wire)
        let expected = try JSONDecoder().decode(CaptureExport.self, from: data)
        #expect(mapped == expected)
        #expect(mapped.sizeSummary == "Source media 300000 bytes, export 200000 bytes (33.3% smaller). 200704 bytes allocated.")
        #expect(mapped.editSummary == "Playback 13000 ms to 9500 ms (26.9% shorter, 2 edits).")
        #expect(mapped.scenarioSummary == nil)
    }

    @Test("Playback changes are independent of file size and edit count", arguments: [
        (14_000, 14_000, "Playback unchanged at 14000 ms."),
        (14_000, 10_760, "Playback 14000 ms to 10760 ms (23.1% shorter)."),
        (1_000, 1_100, "Playback 1000 ms to 1100 ms (10.0% longer)."),
        (0, 1, "Playback 0 ms to 1 ms (longer)."),
        (Int.max, 1, "Playback \(Int.max) ms to 1 ms (>99.9% shorter)."),
        (-1, 1, nil),
        (1, -1, nil),
    ] as [(Int, Int, String?)])
    func playback(source: Int, output: Int, expected: String?) {
        let export = CaptureExport(
            captureID: "example", kind: .video, path: "/tmp/example.mp4", width: 640, height: 480,
            byteCount: 2500, codec: .hevc, durationMilliseconds: output, frames: nil,
            sourceByteCount: 10000, sourceDurationMilliseconds: source
        )
        #expect(export.editSummary == expected)
    }

    @Test("A single edit with and without a source duration", arguments: [
        (14_000, "Playback 14000 ms to 10760 ms (23.1% shorter, 1 edit)."),
        (nil, "Playback is 3240 ms shorter after 1 edit."),
    ] as [(Int?, String)])
    func singleEdit(source: Int?, expected: String) {
        let export = CaptureExport(
            captureID: "example", kind: .video, path: "/tmp/example.mp4", width: 640, height: 480,
            byteCount: 2500, codec: .hevc, durationMilliseconds: 10_760, frames: nil,
            edits: [.init(sourceStartMilliseconds: 1000, sourceEndMilliseconds: 4240,
                          outputStartMilliseconds: 1000, outputEndMilliseconds: 1000)],
            sourceDurationMilliseconds: source
        )
        #expect(export.editSummary == expected)
    }

    @Test("Only logical bytes determine the file size comparison", arguments: [
        (12, 8, "Source media 12 bytes, export 8 bytes (33.3% smaller)."),
        (12, 14, "Source media 12 bytes, export 14 bytes (16.7% larger)."),
        (12, 12, "Source media 12 bytes, export 12 bytes (same size)."),
        (0, 12, "Source media 0 bytes, export 12 bytes."),
        (10_000, 9_999, "Source media 10000 bytes, export 9999 bytes (<0.1% smaller)."),
        (10_000, 10_001, "Source media 10000 bytes, export 10001 bytes (<0.1% larger)."),
        (10_000, 1, "Source media 10000 bytes, export 1 byte (>99.9% smaller)."),
        (10_000, 19_999, "Source media 10000 bytes, export 19999 bytes (>99.9% larger)."),
        (10_000, 20_000, "Source media 10000 bytes, export 20000 bytes (100.0% larger)."),
        (10_000, 20_001, "Source media 10000 bytes, export 20001 bytes (<100.1% larger)."),
        (Int.max, 1, "Source media \(Int.max) bytes, export 1 byte (>99.9% smaller)."),
        (Int.max, Int.max - 1, "Source media \(Int.max) bytes, export \(Int.max - 1) bytes (<0.1% smaller)."),
    ])
    func sizeSummary(source: Int, output: Int, expected: String) {
        let export = CaptureExport(
            captureID: "example", kind: .video, path: "/tmp/example.mp4", width: 640, height: 480,
            byteCount: output, codec: .hevc, durationMilliseconds: nil, frames: nil, sourceByteCount: source
        )
        #expect(export.sizeSummary == expected)
    }

    @Test("Allocation remains reportable without a source size")
    func onlyAllocation() throws {
        let wire = Components.Schemas.CaptureExport(
            captureId: "example", kind: .video, path: "/tmp/example.mp4", width: 640, height: 480,
            byteCount: 2500, allocatedByteCount: 4096
        )
        #expect(try GeneratedModelMapper.captureExport(wire).sizeSummary == "4096 bytes allocated.")
    }

    @Test("Scenario outcomes retain both clocks and distinguish failures outside a step")
    func scenarioSteps() throws {
        let data = Data("""
        {"captureId":"example","kind":"video","path":"/tmp/example.mp4","width":640,"height":480,
         "byteCount":200000,"durationMilliseconds":9500,"scenarioSteps":[
            {"runId":"one","index":0,"tool":"tap","outcome":"passed","partial":true,"effectUncertain":false,
             "sourceStartMilliseconds":0,"sourceEndMilliseconds":150,"outputStartMilliseconds":0,"outputEndMilliseconds":150},
            {"runId":"two","outcome":"failed","partial":false,"effectUncertain":false,
             "sourceStartMilliseconds":500,"sourceEndMilliseconds":500,"outputStartMilliseconds":500,"outputEndMilliseconds":500},
            {"runId":"three","index":0,"tool":"tap","outcome":"cancelled","partial":false,"effectUncertain":true,
             "sourceStartMilliseconds":12000,"sourceEndMilliseconds":12300,"outputStartMilliseconds":8500,"outputEndMilliseconds":8800},
            {"runId":"four","index":0,"tool":"swipe","outcome":"incomplete","partial":true,"effectUncertain":false,
             "sourceStartMilliseconds":12500,"sourceEndMilliseconds":13000,"outputStartMilliseconds":9000,"outputEndMilliseconds":9500}
         ]}
        """.utf8)
        let wire = try JSONDecoder().decode(Components.Schemas.CaptureExport.self, from: data)
        let mapped = try GeneratedModelMapper.captureExport(wire)
        let expected = try JSONDecoder().decode(CaptureExport.self, from: data)
        #expect(mapped == expected)
        #expect(mapped.scenarioSummary == "3 Scenario steps, 1 failure, 1 cancellation, 1 incomplete result.")
    }

    @Test("A single observed step is reported even without edits")
    func singleStep() throws {
        let wire = Components.Schemas.CaptureExport(
            captureId: "example", kind: .video, path: "/tmp/example.mp4", width: 640, height: 480, byteCount: 1,
            scenarioSteps: [.init(
                runId: "one", index: 0, tool: "assert_element", outcome: .failed, partial: false, effectUncertain: false,
                sourceStartMilliseconds: 300, sourceEndMilliseconds: 500,
                outputStartMilliseconds: 300, outputEndMilliseconds: 500
            )]
        )
        #expect(try GeneratedModelMapper.captureExport(wire).scenarioSummary == "1 Scenario step, 1 failure.")
    }

    @Test("Without durations, unchanged timing is reported only when requested")
    func unchanged() throws {
        var wire = Components.Schemas.CaptureExport(
            captureId: "example", kind: .video, path: "/tmp/example.mp4", width: 640, height: 480, byteCount: 1
        )
        #expect(try GeneratedModelMapper.captureExport(wire).editSummary == nil)
        #expect(try GeneratedModelMapper.captureExport(wire).sizeSummary == nil)
        wire.edits = []
        wire.scenarioSteps = []
        #expect(try GeneratedModelMapper.captureExport(wire).editSummary == "Playback timing is unchanged.")
        #expect(try GeneratedModelMapper.captureExport(wire).scenarioSummary == nil)
    }
}
