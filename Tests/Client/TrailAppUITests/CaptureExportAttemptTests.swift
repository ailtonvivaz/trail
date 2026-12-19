import Foundation
import Testing
import TrailAppUI
import TrailClient

@Suite("Capture export progress and recovery")
struct CaptureExportAttemptTests {
    private func capture(
        _ receipts: [CaptureExportStatus] = [], path: String = "/tmp/example.trailcapture"
    ) -> Capture {
        Capture(
            captureID: "sample", kind: .video, name: "Example", deviceID: nil, applicationID: nil,
            phase: .ready, createdAt: .now, path: path, foldable: false, preview: nil,
            image: nil, video: nil, exports: receipts
        )
    }

    private func completed(_ id: String, fileID: String? = nil) -> CaptureExportStatus {
        let file = CaptureExport(
            captureID: "sample", kind: .video, path: "/tmp/example.mp4",
            width: 10, height: 10, byteCount: 100, codec: .h264,
            durationMilliseconds: 200, frames: 4, exportID: fileID ?? id
        )
        return CaptureExportStatus(exportID: id, phase: .completed, startedAt: .now, progress: 100, result: file)
    }

    @Test("progress follows one attempt on the same package and never moves backwards")
    func progress() {
        var attempt = CaptureExportAttempt(capture: capture())
        let id = attempt.id
        attempt.receive(capture([completed(UUID().uuidString)]))
        attempt.receive(capture([completed(id)], path: "/tmp/other.trailcapture"))
        #expect(attempt.progress == nil)
        for percent in [50, 35] {
            attempt.receive(capture([.init(exportID: id, phase: .rendering, startedAt: .now, progress: percent)]))
        }
        #expect(attempt.progress == 0.5)
        attempt.receive(capture([completed(id)]))
        #expect(attempt.progress == 1)
    }

    @MainActor
    @Test("a timeout recovers the original render with no second submission")
    func recoverOnce() async throws {
        let attempt = CaptureExportAttempt(capture: capture())
        var sent: [String?] = []
        let file = try await attempt.run(options: .init()) { options in
            sent.append(options.exportID)
            throw TrailClientError(code: .timeout, message: "Timeout", details: [.init(key: "exportId", value: attempt.id)])
        } recover: {
            attempt.receipt(in: capture([completed(UUID().uuidString), completed(attempt.id)]))
        }
        #expect(sent == [attempt.id])
        #expect(file.exportID == attempt.id)
    }

    @MainActor
    @Test("a different file or an interrupted render cannot replace a destination")
    func rejectOtherFile() async {
        let attempt = CaptureExportAttempt(capture: capture())
        let timeout = TrailClientError(
            code: .timeout, message: "Timeout", details: [.init(key: "exportId", value: attempt.id)]
        )
        let statuses: [CaptureExportStatus] = [
            completed(UUID().uuidString), completed(attempt.id, fileID: UUID().uuidString),
            .init(exportID: attempt.id, phase: .interrupted, startedAt: .now),
        ]
        for status in statuses {
            await #expect(throws: timeout) {
                try await attempt.run(options: .init(), submit: { _ in throw timeout }, recover: { status })
            }
        }
    }
}
