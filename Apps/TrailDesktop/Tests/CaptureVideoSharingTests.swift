import CoreMedia
import Foundation
import Testing
import TrailClient
import TrailMedia
@testable import TrailDesktop

@Suite("Capture video sharing")
struct CaptureVideoSharingTests {
    @Test("Sharing skips verified pauses by default and leaves images alone")
    func defaults() {
        #expect(desktopCapture(video()).sharingOptions() == CaptureExportOptions(mode: .smart, compact: true))
        #expect(desktopCapture(nil).sharingOptions() == CaptureExportOptions())
    }

    @Test("Each playback choice keeps compression and previews the same source picture", arguments: [
        (CaptureExportMode.original, Int64(10_000), Int64(8_250)),
        (.smart, 6_000, 4_250),
        (.accelerated, 7_000, 5_250),
    ])
    func playbackChoice(mode: CaptureExportMode, length: Int64, position: Int64) {
        let recording = video()
        let options = desktopCapture(recording).sharingOptions(playback: mode)
        let preview = recording.previewTiming(mode)
        let source = CMTime(value: 8_250, timescale: 1_000)
        let shown = CMTime(value: position, timescale: 1_000)

        #expect(options == CaptureExportOptions(mode: mode, compact: true))
        #expect(preview.end(CMTime(value: 10, timescale: 1)) == CMTime(value: length, timescale: 1_000))
        #expect(preview.presentationTime(source) == shown)
        #expect(preview.sourceTime(shown) == 8_250_000_000)
    }

    @Test("Switching from 4× to Skip inside a pause resumes after it when switching back to Keep")
    func switchingInsidePause() {
        let recording = video()
        let fast = recording.previewTiming(.accelerated)
        let skip = recording.previewTiming(.smart)
        let keep = recording.previewTiming(.original)

        let source = fast.sourceTime(CMTime(value: 5, timescale: 2))
        #expect(source == 4_000_000_000)
        let join = skip.playbackPosition(for: source)
        #expect(join == CMTime(value: 2, timescale: 1))
        #expect(keep.playbackPosition(for: skip.sourceTime(join)) == CMTime(value: 6, timescale: 1))
    }

    @Test("Unverified timing keeps the entire video in the preview and the shared copy", arguments: [
        video(sections: nil),
        video(sections: []),
        video(endedAt: nil),
        video(duration: nil),
        video(duration: Int.max),
        video(sections: [section(-1, 1_000)]),
        video(sections: [section(2_000, 2_000)]),
        video(sections: [section(6_000, 2_000)]),
        video(sections: [section(2_000, 6_000), section(5_999, 7_000)]),
        video(sections: [section(2_000, 10_001)]),
        video(sound: .unavailable(reason: "capture_failed")),
        video(sound: .recorded(CaptureAudioTrack(
            file: "video/audio.m4a", startMilliseconds: 0, codec: "aac", sampleRate: 48_000,
            channels: 1, byteCount: 80_000, durationMilliseconds: 10_000
        ))),
    ])
    func protectedVideo(_ recording: CaptureVideo) {
        let capture = desktopCapture(recording)
        let unchanged = CaptureExportOptions(mode: .original, compact: true)
        #expect(capture.sharingOptions() == unchanged)
        #expect(capture.sharingOptions(playback: .accelerated) == unchanged)
        #expect(recording.previewTiming(.smart).map == nil)
        #expect(recording.previewTiming(.accelerated).map == nil)
    }

    @Test("Export errors use the message for the affected track or writer", arguments: [
        ("audio_unavailable", "captures.export_audio_failed"),
        ("captions_unavailable", "captures.export_captions_failed"),
        ("media_writer_stalled", "captures.export_stalled"),
        ("unknown_reason", "error.capability_unavailable"),
    ])
    @MainActor
    func exportMessage(reason: String, key: String) {
        let error = TrailClientError(
            code: .capabilityUnavailable, message: "Export failed", details: [.init(key: "reason", value: reason)]
        )
        #expect(CaptureLibrary.videoExportError(error, delivering: false).key == key)
    }

    @Test("Only an invalid destination asks for a new file")
    @MainActor
    func destinationMessage() {
        let error = TrailClientError(code: .invalidArgument, message: "Invalid request")
        #expect(CaptureLibrary.videoExportError(error, delivering: true).key == "captures.export_new_file")
        #expect(CaptureLibrary.videoExportError(error, delivering: false).key == "error.invalid_request")
    }
}

private func section(_ start: Int, _ end: Int) -> CaptureTimeRange {
    CaptureTimeRange(startMilliseconds: start, endMilliseconds: end)
}

private func video(
    sections: [CaptureTimeRange]? = [section(2_000, 6_000)],
    endedAt: Date? = Date(timeIntervalSince1970: 10),
    duration: Int? = 10_000,
    sound: CaptureVideoSound = .off
) -> CaptureVideo {
    CaptureVideo(
        endedAt: endedAt, durationMilliseconds: duration, timeline: "video/timeline.jsonl",
        segments: [], sound: sound, idleSections: sections
    )
}

private func desktopCapture(_ video: CaptureVideo?) -> DesktopCapture {
    let capture = Capture(
        captureID: "example", kind: video == nil ? .image : .video, name: "Example App",
        deviceID: nil, applicationID: nil, phase: .ready, createdAt: Date(timeIntervalSince1970: 0),
        path: "/tmp/example.trailcapture", foldable: false, preview: nil, image: nil, video: video
    )
    return DesktopCapture(capture: capture, title: capture.name, deviceName: "Phone", applicationName: nil)
}
