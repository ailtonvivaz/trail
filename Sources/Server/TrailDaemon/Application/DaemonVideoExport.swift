import Foundation
import TrailRuntime

enum DaemonVideoCodec: String, Sendable, Hashable, CaseIterable {
    case hevc
    case h264
}

/// A video made from a stopped video.
struct DaemonVideoExport: Sendable, Hashable {
    let captureID: String
    let file: URL
    let width: Int
    let height: Int
    let codec: DaemonVideoCodec
    let durationNanoseconds: UInt64
    let frames: UInt64
    let byteCount: UInt64
}

/// The video's timeline as the export reads it: the turn that brings the lit panel upright, over
/// time, and whether the device folds.
struct DaemonVideoTimelineReading: Sendable {
    struct Turn: Sendable, Hashable {
        let t: UInt64
        let quarterTurns: Int
    }

    let turns: [Turn]
    let foldable: Bool

    static func read(_ url: URL, rotateByHeldOrientation: Bool = false) -> DaemonVideoTimelineReading {
        let decoder = JSONDecoder()
        var turns: [Turn] = []
        var foldable = false
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            TrailLogger(.daemon, "captures").debug(
                "Video timeline unreadable; exporting without turns",
                ["error.type": .type(of: error)]
            )
            return DaemonVideoTimelineReading(turns: [], foldable: false)
        }
        for line in text.split(separator: "\n") {
            // A line cut by a crash is the only one that can fail; the rest still count.
            guard let event = try? decoder.decode(ScreenVideoEvent.self, from: Data(line.utf8)),
                  event.kind == .geometry
            else { continue }
            if event.geometry?.display?.isFoldable == true { foldable = true }
            if rotateByHeldOrientation, let held = event.geometry?.devicePhysicalOrientation {
                // A physical iPhone records its native portrait panel: the held orientation is
                // what stands the picture upright. Lying flat (or unknown) keeps the turn in force.
                if let heldTurns = Self.heldQuarterTurns(held) {
                    turns.append(Turn(t: event.t, quarterTurns: heldTurns))
                }
            } else if let quarterTurns = event.uprightQuarterTurns {
                turns.append(Turn(t: event.t, quarterTurns: ((quarterTurns % 4) + 4) % 4))
            }
        }
        return DaemonVideoTimelineReading(turns: turns.sorted { $0.t < $1.t }, foldable: foldable)
    }

    private static func heldQuarterTurns(_ orientation: DevicePhysicalOrientation) -> Int? {
        switch orientation {
        case .portrait: 0
        case .landscapeRight: 1
        case .portraitUpsideDown: 2
        case .landscapeLeft: 3
        case .faceUp, .faceDown, .unknown: nil
        }
    }

    /// The turn in force at `t` (none before the first geometry).
    func quarterTurns(at t: UInt64) -> Int {
        turns.last(where: { $0.t <= t })?.quarterTurns ?? 0
    }
}


/// What every host checks before exporting a video without frame, and what it reads: the timeline's
/// turns, the segments in order and the duration.
struct DaemonVideoExportPlan: Sendable {
    let timeline: DaemonVideoTimelineReading
    let segments: [ScreenVideoSegment]
    let durationNanoseconds: UInt64

    init(
        captureID: String,
        video: DaemonCaptureManifest.Video,
        directory: URL,
        rotateByHeldOrientation: Bool
    ) throws {
        let timeline = DaemonVideoTimelineReading.read(
            directory.appendingPathComponent(video.timeline),
            rotateByHeldOrientation: rotateByHeldOrientation
        )
        let panels = Set(video.segments.map(\.panel))
        guard !timeline.foldable, panels.count <= 1 else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "A foldable's video exports only with its 3D device, not without frame.",
                details: [.init(key: "captureId", value: captureID)]
            )
        }
        let segments = video.segments.sorted { $0.startNanoseconds < $1.startNanoseconds }
        guard !segments.isEmpty, let duration = video.durationNanoseconds else {
            throw TrailError(
                code: .invalidArgument,
                message: "The video has no recorded frames to export.",
                details: [.init(key: "captureId", value: captureID)]
            )
        }
        self.timeline = timeline
        self.segments = segments
        durationNanoseconds = duration
    }
}
