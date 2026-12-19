import Foundation

/// What a Capture holds: one picture of the device or a recording of it.
public enum CaptureKind: String, Codable, Hashable, Sendable, CaseIterable {
    case image
    case video
}

/// An image is `ready` once saved; a video is `recording` until stopped, then `ready`;
/// `interrupted` is a video that ended before it was stopped: its device did not give its screen back
/// (`CaptureVideo.interruptions`), or its daemon went away (its files are readable up to the last
/// fragment written).
public enum CapturePhase: String, Codable, Hashable, Sendable, CaseIterable {
    case recording
    case ready
    case interrupted
}

/// A foldable as a client drew it in 3D: the hinge, the model's rotation (a unit quaternion x, y,
/// z, w) and the share of the fold that turns the whole model, exactly as drawn. In a request,
/// `ageMilliseconds` is how long before it was sent.
public struct CaptureView: Codable, Hashable, Sendable {
    public let ageMilliseconds: Int64?
    public let hingeAngleDegrees: Double
    public let rotation: [Double]
    public let foldTurnShare: Double

    public init(ageMilliseconds: Int64? = nil, hingeAngleDegrees: Double, rotation: [Double], foldTurnShare: Double) {
        self.ageMilliseconds = ageMilliseconds
        self.hingeAngleDegrees = hingeAngleDegrees
        self.rotation = rotation
        self.foldTurnShare = foldTurnShare
    }
}

/// An image's screen and how the device was at that instant.
public struct CaptureImage: Codable, Hashable, Sendable {
    /// The upright PNG inside the Capture's folder.
    public let file: String
    public let width: Int
    public let height: Int
    public let geometry: ScreenGeometry
    public let hingeAngleDegrees: Double?
    public let view: CaptureView?

    public init(
        file: String,
        width: Int,
        height: Int,
        geometry: ScreenGeometry,
        hingeAngleDegrees: Double?,
        view: CaptureView?
    ) {
        self.file = file
        self.width = width
        self.height = height
        self.geometry = geometry
        self.hingeAngleDegrees = hingeAngleDegrees
        self.view = view
    }
}

/// One panel's media while its buffer kept one shape.
public struct CaptureSegment: Codable, Hashable, Sendable {
    public let panel: String
    public let file: String
    public let width: Int
    public let height: Int
    public let codec: String
    public let startMilliseconds: Int
    public let frames: Int
    public let skippedFrames: Int
    public let byteCount: Int

    public init(
        panel: String,
        file: String,
        width: Int,
        height: Int,
        codec: String,
        startMilliseconds: Int,
        frames: Int,
        skippedFrames: Int,
        byteCount: Int
    ) {
        self.panel = panel
        self.file = file
        self.width = width
        self.height = height
        self.codec = codec
        self.startMilliseconds = startMilliseconds
        self.frames = frames
        self.skippedFrames = skippedFrames
        self.byteCount = byteCount
    }
}

/// A video's panels as their native buffers lie plus its timeline of geometry and actions.
public struct CaptureVideo: Codable, Hashable, Sendable {
    /// Nil while recording, or when the video ended before it was stopped.
    public let endedAt: Date?
    public let durationMilliseconds: Int?
    /// The timeline file inside the package (JSON Lines).
    public let timeline: String
    public let segments: [CaptureSegment]
    /// The device's sound: recorded, not asked for, or asked for and unavailable.
    public let sound: CaptureVideoSound
    /// What the screen reader said during the recording, in order; empty when it said nothing. An
    /// export draws it on the picture and carries it as a subtitle track.
    public let captions: [CaptureCaption]
    /// Stretches without pictures, in order, because the device was lost while recording; nil when none.
    public let interruptions: [CaptureInterruption]?
    /// Default Smart edits for playback. Absent until the recording has been checked.
    public let idleSections: [CaptureTimeRange]?
    public let rotateByHeldOrientation: Bool?
    /// The daemon already kept every stretch with sound out of these sections.
    public var hasIdleSections: Bool {
        guard endedAt != nil, let durationMilliseconds, durationMilliseconds <= Int32.max,
              let idleSections, !idleSections.isEmpty else { return false }
        var previous = 0
        for section in idleSections {
            guard section.startMilliseconds >= previous, section.startMilliseconds < section.endMilliseconds,
                  section.endMilliseconds <= durationMilliseconds else { return false }
            previous = section.endMilliseconds
        }
        return true
    }

    /// True when the screen reader spoke during the recording.
    public var speech: Bool { !captions.isEmpty }

    public init(
        endedAt: Date?,
        durationMilliseconds: Int?,
        timeline: String,
        segments: [CaptureSegment],
        sound: CaptureVideoSound = .off,
        captions: [CaptureCaption] = [],
        interruptions: [CaptureInterruption]? = nil,
        idleSections: [CaptureTimeRange]? = nil,
        rotateByHeldOrientation: Bool? = nil
    ) {
        self.endedAt = endedAt
        self.durationMilliseconds = durationMilliseconds
        self.timeline = timeline
        self.segments = segments
        self.sound = sound
        self.captions = captions
        self.interruptions = interruptions
        self.idleSections = idleSections
        self.rotateByHeldOrientation = rotateByHeldOrientation
    }
}

/// A stretch of a video without pictures: the device's connection or its screen stream was lost there.
public struct CaptureInterruption: Codable, Hashable, Sendable {
    /// From the video's start to when the loss was noticed.
    public let startMilliseconds: Int
    /// Until the pictures came back; nil when they did not and the video ended there.
    public let durationMilliseconds: Int?
    /// The error code of what was lost (`runner_unavailable`, `device_changed`, …).
    public let code: String

    public init(startMilliseconds: Int, durationMilliseconds: Int?, code: String) {
        self.startMilliseconds = startMilliseconds
        self.durationMilliseconds = durationMilliseconds
        self.code = code
    }

    /// How a person reads it: "no picture for 3.2 s at 24.2 s (runner_unavailable)".
    public var summary: String {
        let start = String(format: "%.1f s", Double(startMilliseconds) / 1000)
        guard let durationMilliseconds else { return "ended early at \(start) (\(code))" }
        return "no picture for \(String(format: "%.1f s", Double(durationMilliseconds) / 1000)) at \(start) (\(code))"
    }
}

/// One caption of a video: what the screen reader said, from `startMilliseconds` to
/// `endMilliseconds` of the video.
public struct CaptureCaption: Codable, Hashable, Sendable {
    public let text: String
    public let startMilliseconds: Int
    public let endMilliseconds: Int
    /// When the voice would have said the whole text, when it was cut short; else nil.
    public let wholeEndMilliseconds: Int?

    public init(text: String, startMilliseconds: Int, endMilliseconds: Int, wholeEndMilliseconds: Int? = nil) {
        self.text = text
        self.startMilliseconds = startMilliseconds
        self.endMilliseconds = endMilliseconds
        self.wholeEndMilliseconds = wholeEndMilliseconds
    }
}

/// The device's sound of a video. JSON: `{"state":"recorded","track":{...}}`, `{"state":"off"}` or
/// `{"state":"unavailable","reason":"..."}`.
public enum CaptureVideoSound: Codable, Hashable, Sendable {
    case recorded(CaptureAudioTrack)
    case off
    /// `ios_26_or_earlier`, `permission_denied`, `sound_setting_off`, `android_12_or_earlier` or `capture_failed`.
    case unavailable(reason: String)

    private enum CodingKeys: String, CodingKey {
        case state, track, reason
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let state = try container.decode(String.self, forKey: .state)
        switch state {
        case "recorded":
            self = .recorded(try container.decode(CaptureAudioTrack.self, forKey: .track))
        case "off":
            self = .off
        case "unavailable":
            self = .unavailable(reason: try container.decode(String.self, forKey: .reason))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .state,
                in: container,
                debugDescription: "Unknown sound state \(state)."
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .recorded(let track):
            try container.encode("recorded", forKey: .state)
            try container.encode(track, forKey: .track)
        case .off:
            try container.encode("off", forKey: .state)
        case .unavailable(let reason):
            try container.encode("unavailable", forKey: .state)
            try container.encode(reason, forKey: .reason)
        }
    }
}

/// An interval during which the recorder could not collect audio.
public struct CaptureAudioGap: Codable, Hashable, Sendable {
    public let startMilliseconds: Int
    public let durationMilliseconds: Int

    public init(startMilliseconds: Int, durationMilliseconds: Int) {
        self.startMilliseconds = startMilliseconds
        self.durationMilliseconds = durationMilliseconds
    }
}

/// A video's sound file inside the package.
public struct CaptureAudioTrack: Codable, Hashable, Sendable {
    public let file: String
    public let startMilliseconds: Int
    /// `aac` or `aac-eld`.
    public let codec: String
    public let sampleRate: Int
    public let channels: Int
    public let byteCount: Int
    public let durationMilliseconds: Int
    public let gaps: [CaptureAudioGap]?
    public let gapsTruncated: Bool?

    public init(
        file: String,
        startMilliseconds: Int,
        codec: String,
        sampleRate: Int,
        channels: Int,
        byteCount: Int,
        durationMilliseconds: Int,
        gaps: [CaptureAudioGap]? = nil,
        gapsTruncated: Bool? = nil
    ) {
        self.file = file
        self.startMilliseconds = startMilliseconds
        self.codec = codec
        self.sampleRate = sampleRate
        self.channels = channels
        self.byteCount = byteCount
        self.durationMilliseconds = durationMilliseconds
        self.gaps = gaps
        self.gapsTruncated = gapsTruncated
    }
}

/// The device's 2D frame kept with a Capture: geometry here, each layer a PNG
/// inside the package, so it draws the same on a Mac without that device.
public struct CaptureFrame: Codable, Hashable, Sendable {
    public struct Layer: Codable, Hashable, Sendable {
        /// `shell_underlay`, `shell_overlay` or `display_mask`; leave out one you do not know.
        public let role: String
        public let maskPolarity: String?
        public let file: String
        public let source: ScreenRect
        public let destination: ScreenRect

        public init(role: String, maskPolarity: String?, file: String, source: ScreenRect, destination: ScreenRect) {
            self.role = role
            self.maskPolarity = maskPolarity
            self.file = file
            self.source = source
            self.destination = destination
        }
    }

    public let size: ScreenPixelSize
    public let screenRect: ScreenRect
    /// Top left, top right, bottom right, bottom left.
    public let cornerRadii: [Double]
    public let contentRotation: Int
    public let layers: [Layer]

    public init(size: ScreenPixelSize, screenRect: ScreenRect, cornerRadii: [Double], contentRotation: Int, layers: [Layer]) {
        self.size = size
        self.screenRect = screenRect
        self.cornerRadii = cornerRadii
        self.contentRotation = contentRotation
        self.layers = layers
    }
}

/// An image or a video of a device: a `.trailcapture` package on the daemon's host (protocol
/// 1.31). Frame, background and 3D belong to export.
public struct Capture: Codable, Hashable, Sendable, Identifiable {
    public let captureID: String
    public let kind: CaptureKind
    /// The name a copy takes: the title, else the app and the device; never a date.
    public let name: String
    public let title: String?
    public let formatVersion: Int
    public let writerVersion: String?
    /// This host's handle for the device, when it was captured here.
    public let deviceID: String?
    public let deviceName: String?
    public let deviceOS: String?
    public let applicationID: String?
    public let applicationName: String?
    public let applicationVersion: String?
    public let phase: CapturePhase
    public let createdAt: Date
    /// The `.trailcapture` package on the daemon's host.
    public let path: String
    public let foldable: Bool
    /// The captured device's hardware model (`DeviceDescriptor.hardwareModel`): which 3D model
    /// a foldable's pictures are drawn on. Nil when it was not known.
    public let hardwareModel: String?
    /// The first picture as it will leave, full size (PNG inside the package), once drawn.
    public let preview: String?
    /// The preview at most 512 pixels on its longer side.
    public let thumbnail: String?
    /// What the preview holds: `framed2D`, `fold3D` or `bare`.
    public let previewLook: String?
    /// The 2D frame kept with it, when the device has one (a foldable draws in 3D instead).
    public let frame: CaptureFrame?
    public let image: CaptureImage?
    public let video: CaptureVideo?
    /// Active and recent export attempts for this package on the host.
    public var exports: [CaptureExportStatus]?

    public var id: String { captureID }

    public init(
        captureID: String,
        kind: CaptureKind,
        name: String,
        title: String? = nil,
        formatVersion: Int = 1,
        writerVersion: String? = nil,
        deviceID: String?,
        deviceName: String? = nil,
        deviceOS: String? = nil,
        applicationID: String?,
        applicationName: String? = nil,
        applicationVersion: String? = nil,
        phase: CapturePhase,
        createdAt: Date,
        path: String,
        foldable: Bool,
        hardwareModel: String? = nil,
        preview: String?,
        thumbnail: String? = nil,
        previewLook: String? = nil,
        frame: CaptureFrame? = nil,
        image: CaptureImage?,
        video: CaptureVideo?,
        exports: [CaptureExportStatus]? = nil
    ) {
        self.captureID = captureID
        self.kind = kind
        self.name = name
        self.title = title
        self.formatVersion = formatVersion
        self.writerVersion = writerVersion
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.deviceOS = deviceOS
        self.applicationID = applicationID
        self.applicationName = applicationName
        self.applicationVersion = applicationVersion
        self.phase = phase
        self.createdAt = createdAt
        self.path = path
        self.foldable = foldable
        self.hardwareModel = hardwareModel
        self.preview = preview
        self.thumbnail = thumbnail
        self.previewLook = previewLook
        self.frame = frame
        self.image = image
        self.video = video
        self.exports = exports
    }

    /// A file inside the package.
    public func url(_ file: String) -> URL {
        URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(file)
    }

    private enum CodingKeys: String, CodingKey {
        case captureID = "captureId"
        case deviceID = "deviceId"
        case deviceOS = "deviceOs"
        case applicationID = "applicationId"
        case kind, name, title, formatVersion, writerVersion, deviceName, applicationName, applicationVersion
        case phase, createdAt, path, foldable, hardwareModel, preview, thumbnail, previewLook, frame, image, video, exports
    }
}

/// Which Capture: one in the gallery by id, or a `.trailcapture` package anywhere on the daemon's
/// host by absolute path.
public enum CaptureReference: Hashable, Sendable {
    case id(String)
    case path(String)
}

/// A package copied into the gallery; `imported` is false when the gallery already held its id.
public struct CaptureImportResult: Codable, Hashable, Sendable {
    public let capture: Capture
    public let imported: Bool
    public let metadata: ResponseMetadata

    public init(capture: Capture, imported: Bool, metadata: ResponseMetadata) {
        self.capture = capture
        self.imported = imported
        self.metadata = metadata
    }
}

public struct CaptureResult: Codable, Hashable, Sendable {
    public let capture: Capture
    public let metadata: ResponseMetadata
    /// Guidance about the device's sound that starting a video produced; nil when there is none.
    public let soundAdvice: [CaptureSoundAdvice]?

    public init(capture: Capture, metadata: ResponseMetadata, soundAdvice: [CaptureSoundAdvice]? = nil) {
        self.capture = capture
        self.metadata = metadata
        self.soundAdvice = soundAdvice
    }

    public func with(soundAdvice: [CaptureSoundAdvice]) -> CaptureResult {
        CaptureResult(capture: capture, metadata: metadata, soundAdvice: soundAdvice.isEmpty ? nil : soundAdvice)
    }
}

/// A short note about the device's sound after a video starts. One shared decision for the CLI and the MCP;
/// only the wording of the command to run differs by surface.
public struct CaptureSoundAdvice: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        /// A screen reader is on and the video records no sound, so its speech is lost.
        case screenReaderSpeechNotRecorded
        /// macOS refused System Audio Recording for Trail.
        case systemAudioPermissionDenied
        /// The video asked for sound but Record Device Sound is off (iOS Simulator).
        case soundSettingOff
    }

    public enum Surface: Sendable {
        case cli
        case mcp
    }

    public let kind: Kind
    /// The reader's name for a person ("VoiceOver"), for `screenReaderSpeechNotRecorded`.
    public let reader: String?

    public init(kind: Kind, reader: String? = nil) {
        self.kind = kind
        self.reader = reader
    }

    public func text(for surface: Surface) -> String {
        switch kind {
        case .screenReaderSpeechNotRecorded:
            let name = reader ?? "The screen reader"
            return switch surface {
            case .cli: "\(name) is on; pass --device-sound on to keep its speech."
            case .mcp: "\(name) is on; pass deviceSound: true to keep its speech."
            }
        case .systemAudioPermissionDenied:
            return "No device sound: macOS refused System Audio Recording. Allow Trail in System Settings > Privacy & Security > Screen & System Audio Recording."
        case .soundSettingOff:
            return switch surface {
            case .cli: "No device sound: Record Device Sound is off. Turn it on with trail capture settings --device-sound on."
            case .mcp: "No device sound: Record Device Sound is off. Turn it on with set_capture_settings deviceSound: true."
            }
        }
    }
}

extension CaptureVideoSound {
    /// How a person reads the state: "recorded (aac, 12.3 s)", "off" or "unavailable (permission_denied)".
    public var summary: String {
        switch self {
        case .recorded(let track):
            let recorded = "recorded (\(track.codec), \(String(format: "%.1f", Double(track.durationMilliseconds) / 1000)) s)"
            guard let gaps = track.gaps, !gaps.isEmpty else { return recorded }
            let intervals = gaps.prefix(3).map { "\($0.durationMilliseconds) ms at \($0.startMilliseconds) ms" }
            let more = gaps.count > intervals.count || track.gapsTruncated == true
            return recorded + ", audio missing for " + intervals.joined(separator: ", ") + (more ? ", …" : "")
        case .off: return "off"
        case .unavailable(let reason): return "unavailable (\(reason))"
        }
    }
}

public struct CaptureListResult: Codable, Hashable, Sendable {
    public let captures: [Capture]
    public let metadata: ResponseMetadata

    public init(captures: [Capture], metadata: ResponseMetadata) {
        self.captures = captures
        self.metadata = metadata
    }
}

public enum CaptureCodec: String, Codable, Hashable, Sendable, CaseIterable {
    case hevc
    case h264
}

/// The picture's proportion, the device centered in it.
public enum CaptureAspect: String, Codable, Hashable, Sendable, CaseIterable {
    case square
    case portrait
    case fourByFive
    case landscape
}

public enum CaptureExportMode: String, Codable, Hashable, Sendable, CaseIterable {
    case original
    case smart
    case accelerated
    case highlights
}

public enum CapturePauseSensitivity: String, Codable, Hashable, Sendable, CaseIterable {
    case balanced
    case strict
}

public enum CaptureScenarioOutcome: String, Codable, Hashable, Sendable, CaseIterable {
    case passed
    case failed
    case cancelled
    case incomplete
}

/// A recorded step on both video clocks. A run-level event has no step index or tool.
public struct CaptureScenarioStep: Codable, Hashable, Sendable {
    public let runID: String
    public let index: Int?
    public let tool: String?
    public let outcome: CaptureScenarioOutcome
    public let partial: Bool
    public let effectUncertain: Bool
    public let sourceStartMilliseconds: Int
    public let sourceEndMilliseconds: Int
    public let outputStartMilliseconds: Int
    public let outputEndMilliseconds: Int

    public init(
        runID: String,
        index: Int? = nil,
        tool: String? = nil,
        outcome: CaptureScenarioOutcome,
        partial: Bool,
        effectUncertain: Bool,
        sourceStartMilliseconds: Int,
        sourceEndMilliseconds: Int,
        outputStartMilliseconds: Int,
        outputEndMilliseconds: Int
    ) {
        self.runID = runID
        self.index = index
        self.tool = tool
        self.outcome = outcome
        self.partial = partial
        self.effectUncertain = effectUncertain
        self.sourceStartMilliseconds = sourceStartMilliseconds
        self.sourceEndMilliseconds = sourceEndMilliseconds
        self.outputStartMilliseconds = outputStartMilliseconds
        self.outputEndMilliseconds = outputEndMilliseconds
    }

    private enum CodingKeys: String, CodingKey {
        case runID = "runId"
        case index, tool, outcome, partial, effectUncertain
        case sourceStartMilliseconds, sourceEndMilliseconds, outputStartMilliseconds, outputEndMilliseconds
    }
}

/// A half-open interval on the original video's clock.
public struct CaptureTimeRange: Codable, Hashable, Sendable {
    public let startMilliseconds: Int
    public let endMilliseconds: Int

    public init(startMilliseconds: Int, endMilliseconds: Int) {
        self.startMilliseconds = startMilliseconds
        self.endMilliseconds = endMilliseconds
    }
}

/// A change of speed, or a cut when the output interval is empty.
public struct CaptureTimeEdit: Codable, Hashable, Sendable {
    public let sourceStartMilliseconds: Int
    public let sourceEndMilliseconds: Int
    public let outputStartMilliseconds: Int
    public let outputEndMilliseconds: Int

    public init(
        sourceStartMilliseconds: Int,
        sourceEndMilliseconds: Int,
        outputStartMilliseconds: Int,
        outputEndMilliseconds: Int
    ) {
        self.sourceStartMilliseconds = sourceStartMilliseconds
        self.sourceEndMilliseconds = sourceEndMilliseconds
        self.outputStartMilliseconds = outputStartMilliseconds
        self.outputEndMilliseconds = outputEndMilliseconds
    }
}

/// How a Capture leaves: in its device's frame (a foldable always shows its 3D model) on a
/// background, in a proportion, with a video's touches; or the screen upright as drawn. Unset
/// fields take the daemon's defaults (framed, light gray, square, touches on, HEVC).
public struct CaptureExportOptions: Codable, Hashable, Sendable {
    /// A fresh identifier per export, retained across transport recovery for that attempt.
    public var exportID: String?
    public var framed: Bool?
    /// `#RRGGBB`, or `none` for an image with nothing behind the device.
    public var background: String?
    public var aspect: CaptureAspect?
    public var touches: Bool?
    /// `#RRGGBB`.
    public var touchColor: String?
    public var codec: CaptureCodec?
    /// A video's screen reader speech, drawn on the picture and as a subtitle track (the daemon's default is true).
    public var captions: Bool?
    public var mode: CaptureExportMode?
    public var confirmedPauses: [CaptureTimeRange]?
    public var restored: [CaptureTimeRange]?
    /// Failure times in milliseconds on the original video's clock.
    public var failures: [Int]?
    public var minimumPauseMilliseconds: Int?
    public var contextMilliseconds: Int?
    public var beforeFailureMilliseconds: Int?
    public var compact: Bool?
    public var sensitivity: CapturePauseSensitivity?

    public init(
        framed: Bool? = nil,
        background: String? = nil,
        aspect: CaptureAspect? = nil,
        touches: Bool? = nil,
        touchColor: String? = nil,
        codec: CaptureCodec? = nil,
        captions: Bool? = nil,
        mode: CaptureExportMode? = nil,
        confirmedPauses: [CaptureTimeRange]? = nil,
        restored: [CaptureTimeRange]? = nil,
        failures: [Int]? = nil,
        minimumPauseMilliseconds: Int? = nil,
        contextMilliseconds: Int? = nil,
        beforeFailureMilliseconds: Int? = nil,
        compact: Bool? = nil,
        sensitivity: CapturePauseSensitivity? = nil
    ) {
        self.framed = framed
        self.background = background
        self.aspect = aspect
        self.touches = touches
        self.touchColor = touchColor
        self.codec = codec
        self.captions = captions
        self.mode = mode
        self.confirmedPauses = confirmedPauses
        self.restored = restored
        self.failures = failures
        self.minimumPauseMilliseconds = minimumPauseMilliseconds
        self.contextMilliseconds = contextMilliseconds
        self.beforeFailureMilliseconds = beforeFailureMilliseconds
        self.compact = compact
        self.sensitivity = sensitivity
    }
}

/// A Capture written out, on the daemon's host.
public struct CaptureExport: Codable, Hashable, Sendable {
    public let exportID: String?
    public let captureID: String
    public let kind: CaptureKind
    public let path: String
    public let width: Int
    public let height: Int
    public let byteCount: Int
    public let codec: CaptureCodec?
    public let durationMilliseconds: Int?
    public let frames: Int?
    /// True when the video shows the screen reader's speech, drawn and as a subtitle track.
    public let captions: Bool?
    public let edits: [CaptureTimeEdit]?
    public let scenarioSteps: [CaptureScenarioStep]?
    /// Logical bytes in distinct recorded video and audio files.
    public let sourceByteCount: Int?
    /// Filesystem allocation at `path`. Other files may share these blocks.
    public let allocatedByteCount: Int?
    public let sourceDurationMilliseconds: Int?

    public init(
        captureID: String,
        kind: CaptureKind,
        path: String,
        width: Int,
        height: Int,
        byteCount: Int,
        codec: CaptureCodec?,
        durationMilliseconds: Int?,
        frames: Int?,
        captions: Bool? = nil,
        edits: [CaptureTimeEdit]? = nil,
        scenarioSteps: [CaptureScenarioStep]? = nil,
        sourceByteCount: Int? = nil,
        allocatedByteCount: Int? = nil,
        sourceDurationMilliseconds: Int? = nil,
        exportID: String? = nil
    ) {
        self.exportID = exportID
        self.captureID = captureID
        self.kind = kind
        self.path = path
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.codec = codec
        self.durationMilliseconds = durationMilliseconds
        self.frames = frames
        self.captions = captions
        self.edits = edits
        self.scenarioSteps = scenarioSteps
        self.sourceByteCount = sourceByteCount
        self.allocatedByteCount = allocatedByteCount
        self.sourceDurationMilliseconds = sourceDurationMilliseconds
    }

    /// Compare file sizes independently of playback time and filesystem allocation.
    public var sizeSummary: String? {
        guard byteCount >= 0 else { return nil }
        func bytes(_ count: Int) -> String { count == 1 ? "1 byte" : "\(count) bytes" }

        var parts: [String] = []
        if let sourceByteCount, sourceByteCount >= 0 {
            var comparison = "Source media \(bytes(sourceByteCount)), export \(bytes(byteCount))"
            if sourceByteCount == byteCount {
                comparison += " (same size)"
            } else if sourceByteCount > 0 {
                let percent = Self.percentChange(from: sourceByteCount, to: byteCount)
                let direction = byteCount < sourceByteCount ? "smaller" : "larger"
                comparison += " (\(percent) \(direction))"
            }
            parts.append(comparison + ".")
        }
        if let allocatedByteCount, allocatedByteCount >= 0 {
            parts.append("\(bytes(allocatedByteCount)) allocated.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Round to the nearest tenth without implying a change of exactly zero or 100%.
    private static func percentChange(from source: Int, to output: Int) -> String {
        let difference = abs(output - source)
        let tenths = (Int128(difference) * 1_000 + Int128(source) / 2) / Int128(source)
        if tenths == 0 { return "<0.1%" }
        if tenths == 1_000, difference != source {
            return difference < source ? ">99.9%" : "<100.1%"
        }
        return "\(tenths / 10).\(tenths % 10)%"
    }

    /// Prefer the reported durations, including for an export with no edits.
    public var editSummary: String? {
        guard kind == .video else { return nil }
        let count = edits?.count ?? 0
        let editCount = count == 1 ? "1 edit" : "\(count) edits"
        if let source = sourceDurationMilliseconds, let output = durationMilliseconds {
            guard source >= 0, output >= 0 else { return nil }
            if source == output { return "Playback unchanged at \(source) ms." }
            let direction = output < source ? "shorter" : "longer"
            let change = source > 0 ? "\(Self.percentChange(from: source, to: output)) \(direction)" : direction
            let details = count > 0 ? "\(change), \(editCount)" : change
            return "Playback \(source) ms to \(output) ms (\(details))."
        }

        // Older exports report only the cumulative clock offset at the last edit.
        guard let edits else { return nil }
        guard let last = edits.last else { return "Playback timing is unchanged." }
        guard last.outputEndMilliseconds >= 0, last.sourceEndMilliseconds >= last.outputEndMilliseconds else { return nil }
        let saved = last.sourceEndMilliseconds - last.outputEndMilliseconds
        return "Playback is \(saved) ms shorter after \(editCount)."
    }

    /// A failure can precede the first step, so count steps and outcomes separately.
    public var scenarioSummary: String? {
        guard let scenarioSteps, !scenarioSteps.isEmpty else { return nil }
        let steps = scenarioSteps.count { $0.index != nil }
        let failures = scenarioSteps.count { $0.outcome == .failed }
        let cancellations = scenarioSteps.count { $0.outcome == .cancelled }
        let incomplete = scenarioSteps.count { $0.outcome == .incomplete }
        var parts = [
            steps == 1 ? "1 Scenario step" : "\(steps) Scenario steps",
            failures == 1 ? "1 failure" : "\(failures) failures",
        ]
        if cancellations > 0 {
            parts.append(cancellations == 1 ? "1 cancellation" : "\(cancellations) cancellations")
        }
        if incomplete > 0 {
            parts.append(incomplete == 1 ? "1 incomplete result" : "\(incomplete) incomplete results")
        }
        return parts.joined(separator: ", ") + "."
    }

    private enum CodingKeys: String, CodingKey {
        case exportID = "exportId"
        case captureID = "captureId"
        case kind, path, width, height, byteCount, codec, durationMilliseconds, frames, captions, edits, scenarioSteps
        case sourceByteCount, allocatedByteCount, sourceDurationMilliseconds
    }
}

/// One export attempt. Its file is available only when the host confirms completion.
public struct CaptureExportStatus: Codable, Hashable, Sendable {
    public enum Phase: String, Codable, Hashable, Sendable {
        case rendering, completed, failed, interrupted, unavailable
    }

    public let exportID: String
    public let phase: Phase
    public let startedAt: Date
    public let progress: Int?
    public let result: CaptureExport?

    public init(
        exportID: String,
        phase: Phase,
        startedAt: Date,
        progress: Int? = nil,
        result: CaptureExport? = nil
    ) {
        self.exportID = exportID
        self.phase = phase
        self.startedAt = startedAt
        self.progress = progress
        self.result = result
    }

    public var summary: String {
        let prefix = "Export \(exportID)  \(phase.rawValue)"
        if phase == .completed, let result { return "\(prefix)  \(result.path)" }
        if phase == .rendering, let progress { return "\(prefix)  \(progress)%" }
        return prefix
    }

    private enum CodingKeys: String, CodingKey {
        case exportID = "exportId"
        case phase, startedAt, progress, result
    }
}

public struct CaptureExportResult: Codable, Hashable, Sendable {
    public let export: CaptureExport
    public let metadata: ResponseMetadata

    public init(export: CaptureExport, metadata: ResponseMetadata) {
        self.export = export
        self.metadata = metadata
    }
}

public struct CaptureDeleteResult: Codable, Hashable, Sendable {
    public let deleted: [String]
    public let metadata: ResponseMetadata

    public init(deleted: [String], metadata: ResponseMetadata) {
        self.deleted = deleted
        self.metadata = metadata
    }
}
