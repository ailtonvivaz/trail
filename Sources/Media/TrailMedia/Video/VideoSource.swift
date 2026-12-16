import Foundation

/// A recorded video as the export reads it: one file per panel stretch, laid on the video's
/// clock, and the timeline beside them.
public struct VideoSource: Sendable, Hashable {
    public struct Segment: Sendable, Hashable {
        /// File name inside `folder`.
        public let file: String
        /// The panel it shows (`panel-N`).
        public let panel: String
        /// Where the first real picture lands on the video's clock.
        public let startMilliseconds: Int
        /// The panel's native buffer, in pixels.
        public let width: Int
        public let height: Int

        public init(file: String, panel: String, startMilliseconds: Int, width: Int, height: Int) {
            self.file = file
            self.panel = panel
            self.startMilliseconds = startMilliseconds
            self.width = width
            self.height = height
        }
    }

    /// The device's sound: one file for the whole recording, on the video's clock.
    public struct Audio: Sendable, Hashable {
        /// File name inside `folder` (`video/audio.m4a`).
        public let file: String
        /// Where the first sample lands on the video's clock.
        public let startMilliseconds: Int

        public init(file: String, startMilliseconds: Int) {
            self.file = file
            self.startMilliseconds = startMilliseconds
        }
    }

    public let folder: URL
    public let segments: [Segment]
    /// File name of `timeline.jsonl` inside `folder`.
    public let timelineFile: String
    /// Nil while still recording.
    public let durationMilliseconds: Int?
    /// The 3D model a foldable's video is drawn on (`FoldDeviceModel(hardwareModel:)`); nil for
    /// a single-panel device, or a foldable without its own model.
    public let foldModel: FoldDeviceModel?
    /// Nil when the video has no recorded sound.
    public let audio: Audio?
    /// What the screen reader said, drawn on the picture and written as a subtitle track; empty when
    /// it said nothing.
    public let captions: [VideoCaption]

    public init(
        folder: URL,
        segments: [Segment],
        timelineFile: String,
        durationMilliseconds: Int?,
        foldModel: FoldDeviceModel?,
        audio: Audio? = nil,
        captions: [VideoCaption] = []
    ) {
        self.folder = folder
        self.segments = segments
        self.timelineFile = timelineFile
        self.durationMilliseconds = durationMilliseconds
        self.foldModel = foldModel
        self.audio = audio
        self.captions = captions
    }

    public var audioURL: URL? { audio.map { folder.appendingPathComponent($0.file) } }

    public var timelineURL: URL { folder.appendingPathComponent(timelineFile) }
}
