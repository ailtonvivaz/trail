import Foundation
import Testing
import TrailAPITypes
import TrailRuntime
@testable import TrailDaemon

@Suite("Daemon capture export wire")
struct DaemonCaptureExportWireTests {
    @Test("Unspecified options keep the original timing")
    func original() throws {
        let options = try DaemonWireMapper.captureExportOptions(.init(captureId: "example"))
        #expect(options == DaemonCaptureExportOptions())
        #expect(!options.hasVideoEdits)
    }

    @Test("The requested visual sensitivity is preserved", arguments: [
        (Components.Schemas.CapturePauseSensitivity.balanced, VideoEditPlan.Sensitivity.balanced),
        (.strict, .strict),
    ])
    func sensitivity(wire: Components.Schemas.CapturePauseSensitivity, expected: VideoEditPlan.Sensitivity) throws {
        let options = try DaemonWireMapper.captureExportOptions(.init(captureId: "example", sensitivity: wire))
        #expect(options.sensitivity == expected)
        #expect(options.hasVideoEdits)
    }

    @Test("Source milliseconds convert to nanoseconds once")
    func options() throws {
        let options = try DaemonWireMapper.captureExportOptions(.init(
            captureId: "example", mode: .smart,
            confirmedPauses: [.init(startMilliseconds: 0, endMilliseconds: 10_000)],
            restored: [.init(startMilliseconds: 2, endMilliseconds: 3)],
            failures: [0, 2_147_483_647], minimumPauseMilliseconds: 1,
            contextMilliseconds: 500, beforeFailureMilliseconds: 4_000, compact: true
        ))
        let expected = DaemonCaptureExportOptions(
            mode: .smart, confirmedPauses: [0 ..< 10_000_000_000], restored: [2_000_000 ..< 3_000_000],
            failures: [0, 2_147_483_647_000_000], minimumPause: 1_000_000,
            context: 500_000_000, beforeFailure: 4_000_000_000, compact: true
        )
        #expect(options == expected)
        #expect(options.hasVideoEdits)
    }

    @Test("Invalid input fails before UInt64 conversion", arguments: [
        Components.Schemas.CaptureExportRequest(confirmedPauses: [.init(startMilliseconds: -1, endMilliseconds: 2)]),
        .init(confirmedPauses: [.init(startMilliseconds: 1, endMilliseconds: 1)]),
        .init(restored: [.init(startMilliseconds: 2, endMilliseconds: 1)]),
        .init(failures: [Int.max]),
        .init(failures: Array(repeating: 1, count: 1025)),
        .init(minimumPauseMilliseconds: 0),
        .init(contextMilliseconds: 2_147_483_648),
        .init(beforeFailureMilliseconds: Int.min),
    ])
    func invalid(_ request: Components.Schemas.CaptureExportRequest) {
        let error = #expect(throws: TrailError.self) {
            try DaemonWireMapper.captureExportOptions(request)
        }
        #expect(error?.code == .invalidArgument)
    }

    @Test("Changed intervals use milliseconds on both clocks")
    func response() throws {
        let plan = VideoEditPlan(
            duration: 10_000_000_000, mode: .accelerated, confirmedPauses: [0 ..< 10_000_000_000],
            restored: [], failures: [], minimumPause: 5_000_000_000, context: 1_000_000_000,
            beforeFailure: 10_000_000_000, protected: [], events: [], hasAudio: false
        )
        let wire = try DaemonWireMapper.captureExport(.init(
            captureID: "example", kind: .video, file: URL(fileURLWithPath: "/tmp/example.mp4"),
            width: 640, height: 480, byteCount: 1, codec: .hevc, durationNanoseconds: plan.outputDuration,
            frames: nil, edits: plan.edits, sourceByteCount: 20_000, allocatedByteCount: 4_096,
            sourceDurationNanoseconds: 10_000_999_999
        ))
        #expect(wire.durationMilliseconds == 4_000)
        #expect(wire.sourceDurationMilliseconds == 10_000)
        #expect(wire.sourceByteCount == 20_000)
        #expect(wire.byteCount == 1)
        #expect(wire.allocatedByteCount == 4_096)
        #expect(wire.edits == [
            .init(sourceStartMilliseconds: 1_000, sourceEndMilliseconds: 9_000,
                  outputStartMilliseconds: 1_000, outputEndMilliseconds: 3_000)
        ])
        #expect(wire.scenarioSteps == nil)
    }

    @Test("Scenario steps keep both clocks, including run failures before the first step")
    func scenarioSteps() throws {
        let plan = VideoEditPlan(
            duration: 15_000_000_000, mode: .smart, confirmedPauses: [0 ..< 10_000_000_000],
            restored: [], failures: [], minimumPause: 5_000_000_000, context: 1_000_000_000,
            beforeFailure: 1_000_000_000, protected: [], events: [], hasAudio: false
        )
        let mapped = plan.mappedSteps([
            .init(runID: "one", index: nil, tool: nil, outcome: .failed, partial: false, effectUncertain: false,
                  startNanoseconds: 11_000_000_000, endNanoseconds: 11_000_000_000),
            .init(runID: "two", index: 0, tool: "tap", outcome: .cancelled, partial: true, effectUncertain: true,
                  startNanoseconds: 12_000_000_000, endNanoseconds: 12_520_999_999),
        ])
        let wire = try DaemonWireMapper.captureExport(.init(
            captureID: "example", kind: .video, file: URL(fileURLWithPath: "/tmp/example.mp4"),
            width: 640, height: 480, byteCount: 1, codec: .hevc, durationNanoseconds: plan.outputDuration,
            frames: nil, edits: plan.edits, scenarioSteps: mapped
        ))
        let expected: [Components.Schemas.CaptureScenarioStep] = [
            .init(runId: "one", outcome: .failed, partial: false, effectUncertain: false,
                  sourceStartMilliseconds: 11_000, sourceEndMilliseconds: 11_000,
                  outputStartMilliseconds: 3_000, outputEndMilliseconds: 3_000),
            .init(runId: "two", index: 0, tool: "tap", outcome: .cancelled, partial: true, effectUncertain: true,
                  sourceStartMilliseconds: 12_000, sourceEndMilliseconds: 12_520,
                  outputStartMilliseconds: 4_000, outputEndMilliseconds: 4_520),
        ]
        #expect(wire.scenarioSteps == expected)
        #expect(wire.sourceDurationMilliseconds == nil)
        #expect(wire.sourceByteCount == nil)
        #expect(wire.allocatedByteCount == nil)
    }
}
