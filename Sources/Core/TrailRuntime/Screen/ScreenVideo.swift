import Foundation
import TrailVideoTiming
import Synchronization

/// Platform capability of a Session that can record its screen into a video: every panel as its
/// native buffer lies (no frame, no turn), plus a timeline of what happened around it (geometry,
/// actions). Frame, background and the fold's 3D are drawn when a video is exported, never while
/// recording, so a video can be exported again in another look without recording it again.
public protocol ScreenVideoConnection: DeviceSessionConnection {
    /// Starts recording into `request.directory` and returns once the first panel is bound.
    func startScreenVideo(_ request: ScreenVideoRequest) async throws -> any PlatformScreenVideoRecording
}

public struct ScreenVideoRequest: Sendable {
    /// An empty folder the recording owns: media files go here, named by the provider, and the
    /// timeline as `timelineFilename`.
    public let directory: URL

    public static let timelineFilename = "timeline.jsonl"

    /// Whether to record the device's sound next to the picture: the effective request, already
    /// resolved from the setting and the per-recording override.
    public let sound: Bool

    /// The recording this one goes on from, when its Session ended before it was stopped: same folder, same
    /// timeline, same clock. Nil starts a new video.
    public let continuing: (any ScreenVideoContinuation)?

    public init(directory: URL, sound: Bool = false, continuing: (any ScreenVideoContinuation)? = nil) {
        self.directory = directory
        self.sound = sound
        self.continuing = continuing
    }
}

/// A recording that lost its Session, held open for the one that follows on the next Session: its pictures so
/// far are closed and readable, its timeline (and sound file) still take what comes. The provider that handed it
/// over takes it back in `ScreenVideoRequest.continuing`.
public protocol ScreenVideoContinuation: Sendable {
    var timeline: ScreenVideoTimeline { get }

    /// Where the pictures recorded so far end, in nanoseconds from the video's start.
    var endNanoseconds: UInt64 { get }

    /// No recording follows: closes what was held open and returns everything recorded. Idempotent.
    func finish() async -> ScreenVideoMedia
}

public protocol PlatformScreenVideoRecording: Sendable {
    /// Its zero is the instant the provider began taking frames, so the video opens on a picture.
    var timeline: ScreenVideoTimeline { get }

    /// Resolves with an error if the recording's stream or writer terminates unexpectedly before
    /// `stop()` is called, or `nil` when stopped normally. Nil on providers that do not push
    /// mid-recording termination.
    var unexpectedTermination: (@Sendable () async -> TrailError?)? { get }

    /// Nanoseconds from the video's start to this recording's first picture: zero, unless it continues another.
    var startNanoseconds: UInt64 { get }

    /// The Session is going away, or the stream already went: lets go of the device and holds the video open for
    /// the recording that continues it. The recording stops taking pictures before this returns, so the teardown
    /// that follows never reads as a failure of its own. The task gives nil when the provider cannot continue a
    /// recording; it is then stopped, with its files closed.
    func suspend() -> Task<(any ScreenVideoContinuation)?, Never>

    /// Stops recording, closes every file and returns what was written. Idempotent: a second call
    /// returns the same media.
    func stop() async -> ScreenVideoMedia
}

public extension PlatformScreenVideoRecording {
    var unexpectedTermination: (@Sendable () async -> TrailError?)? { nil }

    var startNanoseconds: UInt64 { 0 }

    func suspend() -> Task<(any ScreenVideoContinuation)?, Never> {
        Task {
            _ = await stop()
            return nil
        }
    }
}

/// Why a video ended before anybody stopped it.
public struct ScreenVideoTermination: Sendable {
    public let error: TrailError
    /// What the next Session needs to go on recording the same video; nil when it ended for good.
    public let continuation: (any ScreenVideoContinuation)?

    public init(error: TrailError, continuation: (any ScreenVideoContinuation)? = nil) {
        self.error = error
        self.continuation = continuation
    }
}

/// How a video ended, told once to everyone who asks: the first answer stays.
final class ScreenVideoEnding: Sendable {
    private struct State {
        var resolved = false
        var termination: ScreenVideoTermination?
        var waiters: [CheckedContinuation<ScreenVideoTermination?, Never>] = []
    }

    private let state = Mutex(State())

    /// `nil`: the video was stopped by who recorded it.
    func resolve(_ termination: ScreenVideoTermination?) {
        let waiters = state.withLock { state -> [CheckedContinuation<ScreenVideoTermination?, Never>] in
            guard !state.resolved else { return [] }
            state.resolved = true
            state.termination = termination
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(returning: termination) }
    }

    func value() async -> ScreenVideoTermination? {
        await withCheckedContinuation { continuation in
            let resolved = state.withLock { state -> Bool in
                if !state.resolved { state.waiters.append(continuation) }
                return state.resolved
            }
            if resolved { continuation.resume(returning: state.withLock { $0.termination }) }
        }
    }
}

/// The media of a stopped video: one segment per panel and buffer shape (a panel whose buffer
/// changes shape, a turned classic simulator or the Duo's inner panel laid out upright, starts a
/// new segment).
public struct ScreenVideoMedia: Codable, Sendable, Hashable {
    public let segments: [ScreenVideoSegment]
    public let durationNanoseconds: UInt64
    /// What became of the device's sound: recorded, not asked for, or asked for and unavailable.
    public let sound: ScreenVideoSound
    /// Where the picture stood still and the sound was silent for at least
    /// `StillStretches.minimumDuration`, found while recording; nil when the recorder could not tell
    /// (the video is then read from its files when an edit needs it).
    public let stillStretches: [ScreenVideoStretch]?

    public init(
        segments: [ScreenVideoSegment],
        durationNanoseconds: UInt64,
        sound: ScreenVideoSound = .off,
        stillStretches: [ScreenVideoStretch]? = nil
    ) {
        self.segments = segments
        self.durationNanoseconds = durationNanoseconds
        self.sound = sound
        self.stillStretches = stillStretches
    }

    private enum CodingKeys: String, CodingKey {
        case segments, durationNanoseconds, sound, stillStretches
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        segments = try container.decode([ScreenVideoSegment].self, forKey: .segments)
        durationNanoseconds = try container.decode(UInt64.self, forKey: .durationNanoseconds)
        sound = try container.decodeIfPresent(ScreenVideoSound.self, forKey: .sound) ?? .off
        stillStretches = try container.decodeIfPresent([ScreenVideoStretch].self, forKey: .stillStretches)
    }
}

/// A span of a video's clock.
public struct ScreenVideoStretch: Codable, Sendable, Hashable {
    public let startNanoseconds: UInt64
    public let durationNanoseconds: UInt64

    public init(startNanoseconds: UInt64, durationNanoseconds: UInt64) {
        self.startNanoseconds = startNanoseconds
        self.durationNanoseconds = durationNanoseconds
    }

    public init(_ range: Range<UInt64>) {
        self.init(startNanoseconds: range.lowerBound, durationNanoseconds: range.upperBound - range.lowerBound)
    }

    /// Saturates instead of trapping: a manifest from elsewhere may hold any numbers.
    public var range: Range<UInt64> {
        startNanoseconds ..< startNanoseconds.saturatingAdd(durationNanoseconds)
    }
}

/// The device's sound of a video. JSON: `{"state":"recorded","track":{...}}`, `{"state":"off"}` or
/// `{"state":"unavailable","reason":"..."}`.
public enum ScreenVideoSound: Codable, Sendable, Hashable {
    case recorded(ScreenAudioTrack)
    /// Not asked for.
    case off
    /// Asked for, and the device could not give it.
    case unavailable(ScreenVideoSoundUnavailableReason)

    private enum CodingKeys: String, CodingKey {
        case state, track, reason
    }

    private enum State: String, Codable {
        case recorded, off, unavailable
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(State.self, forKey: .state) {
        case .recorded:
            self = .recorded(try container.decode(ScreenAudioTrack.self, forKey: .track))
        case .off:
            self = .off
        case .unavailable:
            self = .unavailable(try container.decode(ScreenVideoSoundUnavailableReason.self, forKey: .reason))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .recorded(let track):
            try container.encode(State.recorded, forKey: .state)
            try container.encode(track, forKey: .track)
        case .off:
            try container.encode(State.off, forKey: .state)
        case .unavailable(let reason):
            try container.encode(State.unavailable, forKey: .state)
            try container.encode(reason, forKey: .reason)
        }
    }
}

public enum ScreenVideoSoundUnavailableReason: String, Codable, Sendable, Hashable {
    case ios26OrEarlier = "ios_26_or_earlier"
    case permissionDenied = "permission_denied"
    /// The iOS Simulator's gate is closed: Record Device Sound is off and only this video asked for sound.
    case soundSettingOff = "sound_setting_off"
    case android12OrEarlier = "android_12_or_earlier"
    case captureFailed = "capture_failed"
}

public enum ScreenAudioCodec: String, Codable, Sendable, Hashable {
    case aac
    case aacEld = "aac-eld"
}

/// Time on the video clock when the recorder could not collect audio.
/// Quiet samples from a working source are still recorded sound.
public struct ScreenAudioGap: Codable, Sendable, Hashable {
    public let startNanoseconds: UInt64
    public let durationNanoseconds: UInt64

    public init(startNanoseconds: UInt64, durationNanoseconds: UInt64) {
        self.startNanoseconds = startNanoseconds
        self.durationNanoseconds = durationNanoseconds
    }
}

/// The sound file of a video, one track for the whole recording.
public struct ScreenAudioTrack: Codable, Sendable, Hashable {
    /// File name inside the video's folder (`audio.m4a`).
    public let file: String
    /// Nanoseconds from the video's start (the recording clock, as the segments') to the first sample.
    public let startNanoseconds: UInt64
    public let codec: ScreenAudioCodec
    public let sampleRate: Int
    public let channels: Int
    public let byteCount: UInt64
    public let durationNanoseconds: UInt64
    public let gaps: [ScreenAudioGap]?
    public let gapsTruncated: Bool?

    public init(
        file: String,
        startNanoseconds: UInt64,
        codec: ScreenAudioCodec,
        sampleRate: Int,
        channels: Int,
        byteCount: UInt64,
        durationNanoseconds: UInt64,
        gaps: [ScreenAudioGap]? = nil,
        gapsTruncated: Bool? = nil
    ) {
        self.file = file
        self.startNanoseconds = startNanoseconds
        self.codec = codec
        self.sampleRate = sampleRate
        self.channels = channels
        self.byteCount = byteCount
        self.durationNanoseconds = durationNanoseconds
        self.gaps = gaps
        self.gapsTruncated = gapsTruncated
    }
}

public struct ScreenVideoSegment: Codable, Sendable, Hashable {
    /// The panel the segment shows, stable within the video (the provider's framebuffer identity).
    public let panel: String
    /// File name inside the video's folder.
    public let file: String
    public let pixelSize: ScreenPixelSize
    public let codec: String
    /// Nanoseconds from the video's start to the segment's first frame.
    public let startNanoseconds: UInt64
    public let frames: UInt64
    /// Frames replaced while the encoder was busy, or refused by a writer that was not ready.
    public let skippedFrames: UInt64
    public let byteCount: UInt64

    public init(
        panel: String,
        file: String,
        pixelSize: ScreenPixelSize,
        codec: String,
        startNanoseconds: UInt64,
        frames: UInt64,
        skippedFrames: UInt64,
        byteCount: UInt64
    ) {
        self.panel = panel
        self.file = file
        self.pixelSize = pixelSize
        self.codec = codec
        self.startNanoseconds = startNanoseconds
        self.frames = frames
        self.skippedFrames = skippedFrames
        self.byteCount = byteCount
    }
}

/// One thing that happened during a video, at `t` nanoseconds from its start.
public struct ScreenVideoEvent: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable, Hashable {
        /// A panel's segment begins (`panel`, `file`, `pixelSize`).
        case segment
        /// The screen's geometry: interface rotation, held orientation, lit panel and posture.
        case geometry
        /// An input action dispatched to the device (`action`).
        case action
        /// A microphone source change or the start or end of audio delivery.
        case microphone
        /// A foldable's hinge reading (`hingeAngleDegrees`: 180 flat open, 0 closed).
        case fold
        /// A foldable as a client drew it in 3D: `hingeAngleDegrees`, `rotation` (a unit
        /// quaternion x, y, z, w) and `foldTurnShare`, exactly as drawn.
        case view
        /// A phrase the device's screen reader said (`speech`), at `t` when the voice began it.
        case speech
    }

    public let t: UInt64
    public let kind: Kind
    public let panel: String?
    public let file: String?
    public let pixelSize: ScreenPixelSize?
    public let geometry: ScreenGeometry?
    /// With `geometry`: clockwise quarter turns that bring the lit panel's recorded buffer upright
    /// (as the interface draws), so an export never re-derives the provider's buffer layout.
    public let uprightQuarterTurns: Int?
    public let action: ScreenVideoAction?
    public let microphone: MicrophoneEvent?
    public let hingeAngleDegrees: Double?
    public let rotation: [Double]?
    public let foldTurnShare: Double?
    public let speech: ScreenVideoSpeech?

    public init(
        t: UInt64,
        kind: Kind,
        panel: String? = nil,
        file: String? = nil,
        pixelSize: ScreenPixelSize? = nil,
        geometry: ScreenGeometry? = nil,
        uprightQuarterTurns: Int? = nil,
        action: ScreenVideoAction? = nil,
        microphone: MicrophoneEvent? = nil,
        hingeAngleDegrees: Double? = nil,
        rotation: [Double]? = nil,
        foldTurnShare: Double? = nil,
        speech: ScreenVideoSpeech? = nil
    ) {
        self.t = t
        self.kind = kind
        self.panel = panel
        self.file = file
        self.pixelSize = pixelSize
        self.geometry = geometry
        self.uprightQuarterTurns = uprightQuarterTurns
        self.action = action
        self.microphone = microphone
        self.hingeAngleDegrees = hingeAngleDegrees
        self.rotation = rotation
        self.foldTurnShare = foldTurnShare
        self.speech = speech
    }
}

/// A phrase the screen reader said during a video, as the device told it: nothing here is
/// estimated. `t` of its event is when the voice began it (or, on a device that does not tell,
/// when the reader asked to say it).
public struct ScreenVideoSpeech: Codable, Sendable, Hashable {
    /// Where a phrase came from, as the reader tells it.
    public enum Origin: String, Codable, Sendable, Hashable {
        case element
        case announcement
        case system
    }

    public let text: String
    /// Nanoseconds from the video's start to when the voice stopped it; nil when the device does
    /// not tell.
    public let endT: UInt64?
    /// True when the reader cut it short; nil when the device does not tell.
    public let interrupted: Bool?
    /// The reader's id for one piece of feedback, shared by its phrases (an element's name and its
    /// role); nil when the reader does not give one.
    public let group: String?
    public let origin: Origin?

    public init(
        text: String,
        endT: UInt64? = nil,
        interrupted: Bool? = nil,
        group: String? = nil,
        origin: Origin? = nil
    ) {
        self.text = text
        self.endT = endT
        self.interrupted = interrupted
        self.group = group
        self.origin = origin
    }
}

/// The same event the device's microphone history reports. Timestamp is Unix time in
/// seconds; the timeline also records the offset on the video's monotonic clock.
public struct MicrophoneEvent: Codable, Sendable, Hashable {
    public let source: String
    public let kind: String
    public let timestamp: Double
    public let duration: Double?
    public let text: String?
    public let fileName: String?

    public init(
        source: String,
        kind: String,
        timestamp: Double,
        duration: Double? = nil,
        text: String? = nil,
        fileName: String? = nil
    ) {
        self.source = source
        self.kind = kind
        self.timestamp = timestamp
        self.duration = duration
        self.text = text
        self.fileName = fileName
    }
}

/// An input action as the export shows it: where it touched (normalized 0...1, upright as the
/// interface draws), how it moved and who drove it.
public struct ScreenVideoAction: Codable, Sendable, Hashable {
    public enum Driver: String, Codable, Sendable, Hashable {
        /// A person, through the mirror.
        case human
        /// An agent or a script, through the CLI, MCP or REST.
        case agent
    }

    public struct Point: Codable, Sendable, Hashable {
        public let x: Double
        public let y: Double
        /// Milliseconds from the action's start.
        public let ms: UInt64

        /// `x` and `y` keep six decimals: a millionth of the screen, far under a pixel.
        public init(x: Double, y: Double, ms: UInt64) {
            self.x = (x * 1_000_000).rounded() / 1_000_000
            self.y = (y * 1_000_000).rounded() / 1_000_000
            self.ms = ms
        }
    }

    /// `tap`, `doubleTap`, `longPress`, `swipe`, `drag`, `type`, `key`, `home`, `back`, …
    public let name: String
    public let driver: Driver
    public let points: [Point]
    public let durationMilliseconds: UInt64?
    public let text: String?

    public init(
        name: String,
        driver: Driver,
        points: [Point] = [],
        durationMilliseconds: UInt64? = nil,
        text: String? = nil
    ) {
        self.name = name
        self.driver = driver
        self.points = points
        self.durationMilliseconds = durationMilliseconds
        self.text = text
    }
}

/// The video's timeline file: one JSON event per line, appended as they happen, so a crash keeps
/// every event written before it. Events from the provider (segments, geometry) and from the
/// daemon (actions) share the process's monotonic clock.
public final class ScreenVideoTimeline: Sendable {
    public let url: URL
    public let startedAtMonotonicNanoseconds: UInt64

    /// Safety invariant: the handle is only used under the mutex.
    private struct File: @unchecked Sendable {
        let handle: FileHandle?
    }

    private let file: Mutex<File>
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    public init(url: URL, startedAtMonotonicNanoseconds: UInt64) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The video timeline could not be created.",
                details: [.init(key: "file", value: url.lastPathComponent)]
            )
        }
        self.url = url
        self.startedAtMonotonicNanoseconds = startedAtMonotonicNanoseconds
        file = Mutex(File(handle: try FileHandle(forWritingTo: url)))
    }

    /// Nanoseconds from the video's start to `monotonicNanoseconds` (zero before it).
    public func offset(_ monotonicNanoseconds: UInt64) -> UInt64 {
        monotonicNanoseconds > startedAtMonotonicNanoseconds
            ? monotonicNanoseconds - startedAtMonotonicNanoseconds
            : 0
    }

    /// Appends an event; a timeline that cannot be written logs and drops it, never the video.
    public func append(_ event: ScreenVideoEvent) {
        let line: Data
        do {
            line = try encoder.encode(event) + Data([0x0A])
        } catch {
            RuntimeLog.debug(category: "session", "Video event could not be encoded; cause=\(error: error)")
            return
        }
        file.withLock { file in
            do {
                try file.handle?.write(contentsOf: line)
            } catch {
                RuntimeLog.debug(category: "session", "Video event could not be written; cause=\(error: error)")
            }
        }
    }

    /// A closed timeline takes no more events.
    public var isClosed: Bool {
        file.withLock { $0.handle == nil }
    }

    public func close() {
        file.withLock { file in
            do {
                try file.handle?.close()
            } catch {
                RuntimeLog.debug(category: "session", "Video timeline did not close cleanly; cause=\(error: error)")
            }
            file = File(handle: nil)
        }
    }
}

/// A video being recorded on a Session: stopping it closes its files and releases its hold on the
/// Session's screen.
public struct ScreenVideo: Sendable {
    public let clipID: String
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let timeline: ScreenVideoTimeline
    /// Nanoseconds from the video's start to the first picture of this recording: zero, unless it continues one.
    public let startNanoseconds: UInt64
    private let ending: ScreenVideoEnding
    private let stopOperation: @Sendable () async -> ScreenVideoMedia

    init(
        clipID: String,
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        timeline: ScreenVideoTimeline,
        startNanoseconds: UInt64,
        ending: ScreenVideoEnding,
        stop: @escaping @Sendable () async -> ScreenVideoMedia
    ) {
        self.clipID = clipID
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.timeline = timeline
        self.startNanoseconds = startNanoseconds
        self.ending = ending
        stopOperation = stop
    }

    /// Waits until the video ends: why, if it ended before `stop()` (its Session was retired, the stream was lost,
    /// the screen was taken, a file could not be written), or nil when it was stopped.
    public func termination() async -> ScreenVideoTermination? {
        await ending.value()
    }

    public func stop() async -> ScreenVideoMedia {
        await stopOperation()
    }
}
