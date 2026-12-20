import Foundation
import Synchronization
import TrailRuntime
import TrailScreenRecording

/// A video of an iOS Simulator: every panel that draws gets its own `IOSSimulatorVideoTrack`, in
/// the panel's native buffer layout. A buffer that changes shape (a classic simulator turned, the
/// Duo's inner panel laid out upright while unfolded) closes the panel's segment and opens the
/// next, so a file never changes size. Geometry changes go to the timeline as they reach the hub.
///
/// Fed on the hub's media queue; `stop` may run anywhere.
final class IOSSimulatorVideoRecorder: PlatformScreenVideoRecording, Sendable {
    private struct Panel {
        let name: String
        var track: IOSSimulatorVideoTrack
        var segment: Int
        var startNanoseconds: UInt64
    }

    private struct Closed: Sendable {
        let panel: String
        let startNanoseconds: UInt64
        let track: IOSSimulatorVideoTrack
        let statistics: IOSSimulatorVideoTrack.Statistics
    }

    private struct State {
        var panels: [String: Panel] = [:]
        var lastGeometry: ScreenGeometry?
        var lastTurns: Int?
        var lastHinge: Double?
        var stopped = false
        var closing: [Task<Closed, Never>] = []
        var media: ScreenVideoMedia?
    }

    private let directory: URL
    let timeline: ScreenVideoTimeline
    private let mediaQueue: DispatchQueue
    private let detach: @Sendable () -> Void
    /// The simulator's sound, when the recording asked for it: the writer owns `audio.m4a`, the tap feeds it.
    private let audio: (sink: ScreenAudioWriter, tap: IOSSimulatorAudioTap)?
    /// Told of every picture that changes and every block of sound, to find the still stretches.
    private let stillness: ScreenVideoStillness
    private let state = Mutex(State())
    /// Serializes `stop` callers so a second one waits for the first's media.
    private let stopping = Mutex<Task<ScreenVideoMedia, Never>?>(nil)

    init(
        directory: URL,
        timeline: ScreenVideoTimeline,
        mediaQueue: DispatchQueue,
        audio: (sink: ScreenAudioWriter, tap: IOSSimulatorAudioTap)? = nil,
        stillness: ScreenVideoStillness = ScreenVideoStillness(),
        detach: @escaping @Sendable () -> Void
    ) {
        self.audio = audio
        self.stillness = stillness
        self.directory = directory
        self.timeline = timeline
        self.mediaQueue = mediaQueue
        self.detach = detach
    }

    /// The sound writer of this recording (`nil` without sound); the tap feeds it.
    var audioSink: ScreenAudioWriter? { audio?.sink }

    /// Starts the tap on the simulator `udid`. Called once, after the screen source is running. Failures end
    /// in `audioSink.abandon`, never in the video.
    func startAudio(udid: String) {
        guard let audio else { return }
        audio.tap.start(udid: udid, sink: audio.sink)
    }

    /// A frame from any panel: the lit one or the one going dark.
    func record(_ frame: IOSSimulatorFramebuffer) {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        guard frame.width > 0, frame.height > 0 else { return }
        let at = timeline.offset(frame.capturedAtMonotonicNanoseconds)
        let (track, opened) = state.withLock { state -> (IOSSimulatorVideoTrack?, ScreenVideoEvent?) in
            guard !state.stopped else { return (nil, nil) }
            let key = frame.descriptor.identifier
            if let panel = state.panels[key],
               panel.track.width == frame.width, panel.track.height == frame.height
            {
                return (panel.track, nil)
            }
            let name = state.panels[key]?.name ?? "panel-\(state.panels.count)"
            let segment = (state.panels[key]?.segment ?? 0) + 1
            if let previous = state.panels[key] {
                state.closing.append(Self.close(previous, at: frame.capturedAtMonotonicNanoseconds))
            }
            // One folder per panel, its segments in order: `panel-0/0001.mp4`.
            let file = "\(name)/\(String(format: "%04d", segment)).mp4"
            do {
                try FileManager.default.createDirectory(
                    at: directory.appendingPathComponent(name, isDirectory: true),
                    withIntermediateDirectories: true
                )
                let track = try IOSSimulatorVideoTrack(
                    url: directory.appendingPathComponent(file),
                    width: frame.width,
                    height: frame.height,
                    startNanoseconds: timeline.startedAtMonotonicNanoseconds,
                    mediaQueue: mediaQueue,
                    stillness: stillness
                )
                state.panels[key] = Panel(name: name, track: track, segment: segment, startNanoseconds: at)
                IOSSimulatorLog.runtime.debug(
                    "Video segment opened file=\(file, privacy: .private) size=\(frame.width, privacy: .public)x\(frame.height, privacy: .public)"
                )
                return (track, ScreenVideoEvent(
                    t: at,
                    kind: .segment,
                    panel: name,
                    file: file,
                    pixelSize: try ScreenPixelSize(width: frame.width, height: frame.height)
                ))
            } catch {
                state.panels.removeValue(forKey: key)
                IOSSimulatorLog.runtime.debug(
                    "Video segment could not open; file=\(file, privacy: .private) cause=\(error: error)"
                )
                return (nil, nil)
            }
        }
        if let opened { timeline.append(opened) }
        track?.append(frame)
    }

    /// The geometry the hub published with a lit-panel frame and the turn that brings that frame
    /// upright; only a change reaches the timeline.
    func record(
        _ geometry: ScreenGeometry,
        uprightQuarterTurns: Int,
        atMonotonicNanoseconds monotonic: UInt64
    ) {
        let changed = state.withLock { state -> Bool in
            guard !state.stopped,
                  state.lastGeometry != geometry || state.lastTurns != uprightQuarterTurns
            else { return false }
            state.lastGeometry = geometry
            state.lastTurns = uprightQuarterTurns
            return true
        }
        guard changed else { return }
        timeline.append(ScreenVideoEvent(
            t: timeline.offset(monotonic),
            kind: .geometry,
            geometry: geometry,
            uprightQuarterTurns: uprightQuarterTurns
        ))
    }

    /// A hinge reading; one that moved less than `hingeStepDegrees` since the last recorded is
    /// dropped (the guest reports at 60 Hz through a sweep and jitters a little at rest).
    func record(hingeAngleDegrees degrees: Double, atMonotonicNanoseconds monotonic: UInt64) {
        let changed = state.withLock { state -> Bool in
            guard !state.stopped,
                  state.lastHinge.map({ abs($0 - degrees) >= Self.hingeStepDegrees }) ?? true
            else { return false }
            state.lastHinge = degrees
            return true
        }
        guard changed else { return }
        timeline.append(ScreenVideoEvent(
            t: timeline.offset(monotonic),
            kind: .fold,
            hingeAngleDegrees: degrees
        ))
    }

    static let hingeStepDegrees = 0.5

    func stop() async -> ScreenVideoMedia {
        let task = stopping.withLock { current -> Task<ScreenVideoMedia, Never> in
            if let current { return current }
            let task = Task { await self.finish() }
            current = task
            return task
        }
        return await task.value
    }

    private func finish() async -> ScreenVideoMedia {
        detach()
        // The tap stops first, so its last blocks are in the writer before the file closes.
        await audio?.tap.stop()
        let stop = ContinuousRuntimeClock().now()
        let closing: [Task<Closed, Never>] = mediaQueue.sync {
            state.withLock { state in
                state.stopped = true
                let open = state.panels.values.map { Self.close($0, at: stop) }
                state.panels.removeAll()
                defer { state.closing.removeAll() }
                return state.closing + open
            }
        }
        var segments: [ScreenVideoSegment] = []
        for task in closing {
            let closed = await task.value
            guard closed.statistics.writtenFrames > 0,
                  let size = try? ScreenPixelSize(width: closed.track.width, height: closed.track.height)
            else { continue }
            segments.append(ScreenVideoSegment(
                panel: closed.panel,
                // Named from the recording's folder, as the timeline names it.
                file: "\(closed.track.url.deletingLastPathComponent().lastPathComponent)/\(closed.track.url.lastPathComponent)",
                pixelSize: size,
                codec: "hevc",
                startNanoseconds: closed.startNanoseconds,
                frames: closed.statistics.writtenFrames,
                skippedFrames: closed.statistics.skippedFrames,
                byteCount: closed.statistics.writtenBytes
            ))
        }
        segments.sort { ($0.startNanoseconds, $0.file) < ($1.startNanoseconds, $1.file) }
        let duration = timeline.offset(stop)
        let sound: ScreenVideoSound
        if let audio {
            sound = await audio.sink.finish(endingAtOffset: duration)
        } else {
            sound = .off
        }
        let media = ScreenVideoMedia(
            segments: segments,
            durationNanoseconds: duration,
            sound: sound,
            stillStretches: stillness.stretches(durationNanoseconds: duration, sound: sound)
        )
        IOSSimulatorLog.runtime.debug(
            "Video stopped segments=\(segments.count, privacy: .public) duration=\(media.durationNanoseconds / 1_000_000, privacy: .public)ms"
        )
        return media
    }

    private static func close(_ panel: Panel, at monotonic: UInt64) -> Task<Closed, Never> {
        let track = panel.track
        return Task {
            let statistics = await track.finish(stopNanoseconds: monotonic)
            return Closed(panel: panel.name, startNanoseconds: panel.startNanoseconds, track: track, statistics: statistics)
        }
    }
}
