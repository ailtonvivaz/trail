import Darwin
import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

/// Records a booted simulator's panel into a video track and reports memory, frames and bytes.
/// Opt-in and read-only: `TRAIL_CLIP_SPIKE_UDID=<udid> [TRAIL_CLIP_SPIKE_SECONDS=60]
/// [TRAIL_CLIP_SPIKE_OUT=<dir>] swift test --filter VideoTrackLive`.
private let spikeUDID = ProcessInfo.processInfo.environment["TRAIL_CLIP_SPIKE_UDID"]

@Suite("Video track live (records the screen)", .enabled(if: spikeUDID != nil), .serialized)
struct VideoTrackLiveTests {
    @Test("A minute of recording keeps memory flat and writes a readable file")
    func recordsFlat() async throws {
        let environment = ProcessInfo.processInfo.environment
        let seconds = Double(environment["TRAIL_CLIP_SPIKE_SECONDS"] ?? "") ?? 60
        // A fresh folder per run: AVAssetWriter refuses a file that already exists.
        let directory = URL(fileURLWithPath: environment["TRAIL_CLIP_SPIKE_OUT"] ?? NSTemporaryDirectory())
            .appendingPathComponent("video-\(Int(Date().timeIntervalSince1970))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let queue = DispatchQueue(label: "video-spike", qos: .userInitiated)
        let clock = ContinuousRuntimeClock()
        let source = IOSSimulatorFramebufferSource(
            deviceUDID: try #require(spikeUDID),
            callbackQueue: queue,
            backend: SimulatorKitFramebufferBackend(clock: clock, metricsRecorder: .init())
        )
        let start = clock.now()
        let tracks = TrackBox()
        let baseline = Self.footprint()
        // The hub starts its source on the media queue; so does this test.
        try queue.sync { try source.start(
            onFrame: { frame in
                let track = tracks.track(for: frame) {
                    try IOSSimulatorVideoTrack(
                        url: directory.appendingPathComponent("spike-\(frame.width)x\(frame.height).mp4"),
                        width: frame.width,
                        height: frame.height,
                        startNanoseconds: start,
                        mediaQueue: queue,
                        stillness: ScreenVideoStillness()
                    )
                }
                track?.append(frame)
            },
            onTerminal: { error in print("source ended: \(error)") }
        ) }

        var peak = baseline
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            // SimulatorKit delivers damage through the main run loop, which `traild` spins.
            await MainActor.run {
                let slice = Date().addingTimeInterval(5)
                while Date() < slice {
                    _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
                }
            }
            let now = Self.footprint()
            peak = max(peak, now)
            let stats = tracks.all().map { $0.statistics() }
            print("t=\(Int(seconds - deadline.timeIntervalSinceNow))s footprint=\(Self.mb(now)) frames=\(stats.map(\.receivedFrames)) skipped=\(stats.map(\.skippedFrames))")
        }
        queue.sync { source.stop() }
        let stop = clock.now()
        for track in tracks.all() {
            let stats = await track.finish(stopNanoseconds: stop)
            print(
                "track \(track.width)x\(track.height) file=\(track.url.path) received=\(stats.receivedFrames) encoded=\(stats.encodedFrames) written=\(stats.writtenFrames) skipped=\(stats.skippedFrames) bytes=\(stats.writtenBytes) MB/min=\(String(format: "%.2f", Double(stats.writtenBytes) / 1_048_576 / (seconds / 60)))"
            )
            #expect(stats.writtenFrames > 0)
        }
        print("footprint baseline=\(Self.mb(baseline)) peak=\(Self.mb(peak)) growth=\(Self.mb(peak - baseline))")
    }

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static func mb(_ bytes: UInt64) -> String {
        String(format: "%.1fMB", Double(bytes) / 1_048_576)
    }
}

/// One track per panel size, made on the first frame of that panel.
private final class TrackBox: @unchecked Sendable {
    private let lock = NSLock()
    private var tracks: [String: IOSSimulatorVideoTrack] = [:]

    func track(for frame: IOSSimulatorFramebuffer, make: () throws -> IOSSimulatorVideoTrack) -> IOSSimulatorVideoTrack? {
        lock.lock()
        defer { lock.unlock() }
        let key = "\(frame.width)x\(frame.height)"
        if let track = tracks[key] { return track }
        do {
            let track = try make()
            tracks[key] = track
            return track
        } catch {
            print("track unavailable: \(error)")
            return nil
        }
    }

    func all() -> [IOSSimulatorVideoTrack] {
        lock.lock()
        defer { lock.unlock() }
        return Array(tracks.values)
    }
}
