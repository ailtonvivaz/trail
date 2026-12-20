import Foundation
import TrailInstallation
import TrailRuntime
import TrailTools
import TrailWorkspace

enum DaemonCaptureKind: String, Codable, Sendable, Hashable {
    case image
    case video
}

/// A foldable's 3D view as a client drew it: the hinge, the model's rotation (x, y, z, w) and the
/// share of the fold that turns the whole model, exactly as drawn.
struct DaemonCaptureView: Codable, Sendable, Hashable {
    let hingeAngleDegrees: Double
    let rotation: [Double]
    let foldTurnShare: Double
}

/// The `.trailcapture` package. `formatVersion`
/// rises only when a change breaks the reader before it; an additive change (a new optional field,
/// a new timeline event) keeps it, and readers ignore what they do not know. Every version ever
/// written stays readable.
enum DaemonCaptureFormat {
    static let current = 1
    static let readable = 1...1
    static let packageExtension = "trailcapture"
    static let manifestFilename = "manifest.json"
    static let previewFile = "QuickLook/Preview.png"
    /// A video's first picture in its frame, clean: what the app shows and copies. Its
    /// `Preview.png` is the card Quick Look shows (on white, with ▶ and its length).
    static let posterFile = "QuickLook/Poster.png"
    static let thumbnailFile = "QuickLook/Thumbnail.png"
    static let thumbnailLongSide = 512
    /// How previews are drawn now; a package drawn by an older daemon is drawn again at start.
    static let previewRevision = 4
    static let videoFolder = "video"
    static let frameFolder = "frame"

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            // Milliseconds as written; a reader also takes whole seconds.
            if text.contains(".") {
                return try Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            }
            return try Date(text, strategy: .iso8601)
        }
        return decoder
    }
}

/// A device's frame artwork as resolved when a Capture began, with its images, so the Capture
/// draws the same later on a Mac without that device.
struct DaemonCaptureFrameArt: Sendable, Hashable {
    struct Layer: Sendable, Hashable {
        let role: DeviceFrameLayerRole
        let maskPolarity: DeviceFrameMaskPolarity?
        let sourceRect: ScreenRect
        let destinationRect: ScreenRect
        let png: Data
    }

    let frameSize: ScreenPixelSize
    let displayRect: ScreenRect
    let cornerRadii: DeviceFrameCornerRadii
    let contentRotation: Int
    let layers: [Layer]
}

/// What a Capture is, inside its package: `manifest.json`, format version 1.
struct DaemonCaptureManifest: Codable, Sendable, Hashable {
    /// The Trail that wrote the package; for messages and diagnosis, never to decide whether it opens.
    struct Writer: Codable, Sendable, Hashable {
        let name: String
        let version: String
        let build: String?

        static var current: Writer {
            let info = Bundle.main.infoDictionary
            return Writer(
                name: "Trail",
                version: TrailProductVersion.current.description,
                build: info?["CFBundleVersion"] as? String
            )
        }
    }

    /// The device as it was: what it is, readable on any Mac. `id` is this host's handle for it.
    struct Device: Codable, Sendable, Hashable {
        let id: String?
        let platform: String
        let kind: String
        var name: String?
        var os: String?
        let foldable: Bool
        /// The hardware model (`DeviceDescriptor.hardwareModel`): which 3D model a foldable's
        /// pictures are drawn on. Absent in packages written before it was kept, or when unknown.
        var hardwareModel: String?
    }

    struct Application: Codable, Sendable, Hashable {
        let id: String
        var name: String?
        var version: String?
        var build: String?
    }

    struct Image: Codable, Sendable, Hashable {
        static let filename = "screen.png"

        let file: String
    }

    /// What the device reported about its fold when an image was taken.
    struct Fold: Codable, Sendable, Hashable {
        let hingeAngleDegrees: Double?
    }

    /// The 2D frame kept with the Capture: geometry here, artwork in `frame/`.
    struct Frame: Codable, Sendable, Hashable {
        struct Layer: Codable, Sendable, Hashable {
            /// A `DeviceFrameLayerRole`; one this reader does not know is left out when drawing.
            let role: String
            let maskPolarity: String?
            let file: String
            let source: ScreenRect
            let destination: ScreenRect
        }

        let size: ScreenPixelSize
        let screenRect: ScreenRect
        let cornerRadii: DeviceFrameCornerRadii
        let contentRotation: Int
        let layers: [Layer]
    }

    /// The first picture as it will leave, at full size, and its thumbnail. `look` tells a reader
    /// that cannot draw the 3D model what the picture already holds: `framed2D`, `fold3D` or `bare`.
    struct Preview: Codable, Sendable, Hashable {
        let file: String
        let thumbnail: String?
        let look: String
        /// What Quick Look shows when it is not `file`: a video's card (first picture on white,
        /// with ▶ and its length).
        var quickLook: String?
        /// `DaemonCaptureFormat.previewRevision` when drawn; absent = drawn before revisions.
        var revision: Int?
    }

    struct Video: Codable, Sendable, Hashable {
        let timeline: String
        /// A stretch without pictures: the device's connection or its screen stream was lost there.
        struct Interruption: Codable, Sendable, Hashable {
            let startNanoseconds: UInt64
            /// Until the pictures came back; nil when they did not and the video ended there.
            let durationNanoseconds: UInt64?
            /// A `TrailErrorCode`.
            let code: String
        }

        /// Nil while recording, or when the video ended before it was stopped.
        var endedAt: Date?
        var durationNanoseconds: UInt64?
        var segments: [ScreenVideoSegment]
        /// The device's sound; a manifest without it is `.off`.
        var sound: ScreenVideoSound = .off
        /// What the screen reader said during the recording (`ScreenVideoCaptions`, read from the
        /// timeline at the stop); absent when it said nothing.
        var captions: [ScreenVideoCaption]?
        /// In order; nil when nothing was lost.
        var interruptions: [Interruption]?
        /// Scenario results observed while this video was recording, on its own clock.
        var scenarioSteps: [VideoScenarioStep]?
        /// Fresh readiness observations between successful interactions. Only
        /// the times are retained. An export also checks the pictures and events.
        var observedPauses: [Range<UInt64>]?
        /// Default Smart edits for live playback, produced with the poster.
        /// Never used as evidence for an export.
        var idleSections: [Range<UInt64>]?

        /// The media that contributes to playback, excluding artwork, previews and event data.
        var mediaFiles: [String] {
            var files = segments.map(\.file)
            if case let .recorded(track) = sound { files.append(track.file) }
            return files
        }

        init(
            timeline: String,
            endedAt: Date?,
            durationNanoseconds: UInt64?,
            segments: [ScreenVideoSegment],
            sound: ScreenVideoSound = .off,
            interruptions: [Interruption]? = nil
        ) {
            self.timeline = timeline
            self.endedAt = endedAt
            self.durationNanoseconds = durationNanoseconds
            self.segments = segments
            self.sound = sound
            self.interruptions = interruptions
        }

        private enum CodingKeys: String, CodingKey {
            case timeline, endedAt, durationNanoseconds, segments, sound, captions, interruptions, scenarioSteps
            case observedPauses, idleSections
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            timeline = try container.decode(String.self, forKey: .timeline)
            endedAt = try container.decodeIfPresent(Date.self, forKey: .endedAt)
            durationNanoseconds = try container.decodeIfPresent(UInt64.self, forKey: .durationNanoseconds)
            segments = try container.decode([ScreenVideoSegment].self, forKey: .segments)
            sound = try container.decodeIfPresent(ScreenVideoSound.self, forKey: .sound) ?? .off
            captions = try container.decodeIfPresent([ScreenVideoCaption].self, forKey: .captions)
            interruptions = try container.decodeIfPresent([Interruption].self, forKey: .interruptions)
            scenarioSteps = try container.decodeIfPresent([VideoScenarioStep].self, forKey: .scenarioSteps)
            observedPauses = try container.decodeIfPresent([Range<UInt64>].self, forKey: .observedPauses)
            idleSections = try container.decodeIfPresent([Range<UInt64>].self, forKey: .idleSections)
        }
    }

    let formatVersion: Int
    let writer: Writer
    let id: String
    let kind: DaemonCaptureKind
    var title: String?
    let createdAt: Date
    var device: Device
    var app: Application?
    let screen: ScreenGeometry?
    var image: Image?
    var video: Video?
    var fold: Fold?
    var view: DaemonCaptureView?
    var frame: Frame?
    var preview: Preview?

    var rotateByHeldOrientation: Bool { device.platform == "ios" && device.kind == "physical" }

    /// The name a copy of the Capture takes: its title, else the app and the device, never a date.
    var displayName: String {
        let base = if let title, !title.isEmpty {
            title
        } else if let app = app?.name, let device = device.name {
            "\(app) – \(device)"
        } else {
            app?.name ?? device.name ?? "Capture"
        }
        return base.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }
}

/// A Capture as clients see it: a video the daemon still records is `recording`; one with no end is
/// `interrupted`: its device did not come back (`Video.interruptions` says so), or its daemon went away (its files
/// are readable up to the last fragment and timeline line written).
struct DaemonCaptureStatus: Sendable, Hashable {
    enum Phase: String, Sendable, Hashable {
        case recording
        case ready
        case interrupted
    }

    let manifest: DaemonCaptureManifest
    let phase: Phase
    let directory: URL
    var exports: [DaemonCaptureExportStatus]?

    /// A Capture at rest: no daemon records it.
    init(resting manifest: DaemonCaptureManifest, directory: URL) {
        self.manifest = manifest
        phase = manifest.kind == .video && manifest.video?.endedAt == nil ? .interrupted : .ready
        self.directory = directory
    }

    init(manifest: DaemonCaptureManifest, phase: Phase, directory: URL) {
        self.manifest = manifest
        self.phase = phase
        self.directory = directory
    }
}

/// A Capture written out: its file and what it holds.
struct DaemonCaptureExport: Codable, Sendable, Hashable {
    let captureID: String
    let kind: DaemonCaptureKind
    var file: URL
    let width: Int
    let height: Int
    let byteCount: UInt64
    let codec: DaemonVideoCodec?
    let durationNanoseconds: UInt64?
    let frames: UInt64?
    /// True when the video shows the screen reader's speech, drawn and as a subtitle track.
    var captions = false
    var edits: [VideoEditPlan.Edit]? = nil
    var scenarioSteps: [VideoScenarioStep.Mapped]? = nil
    var sourceByteCount: UInt64? = nil
    var allocatedByteCount: UInt64? = nil
    var sourceDurationNanoseconds: UInt64? = nil
    var exportID: String? = nil
}

/// How a Capture leaves: in its device's frame or as the bare screen, and the frame's look.
struct DaemonCaptureExportOptions: Sendable, Hashable {
    enum Aspect: String, Sendable, Hashable {
        case square
        case portrait
        case fourByFive
        case landscape
    }

    struct Color: Sendable, Hashable {
        let red: Double
        let green: Double
        let blue: Double
    }

    var framed = true
    /// Nil: nothing behind the device (images only).
    var background: Color? = Color(red: 0.96, green: 0.96, blue: 0.97)
    var aspect: Aspect = .square
    var touches = true
    var touchColor = Color(red: 0, green: 0.48, blue: 1)
    var codec: DaemonVideoCodec = .hevc
    /// A video's screen reader speech, drawn on the picture and as a subtitle track.
    var captions = true
    var mode: VideoEditPlan.Mode = .original
    /// All times use the recording's monotonic nanosecond clock.
    var confirmedPauses: [Range<UInt64>] = []
    var restored: [Range<UInt64>] = []
    var failures: [UInt64] = []
    var minimumPause: UInt64?
    var context: UInt64?
    var beforeFailure: UInt64?
    var compact = false
    var sensitivity: VideoEditPlan.Sensitivity?

    var hasVideoEdits: Bool {
        mode != .original || compact || hasPauseOptions
    }

    /// Options that only shape how pauses are edited. Original keeps the full timing, so
    /// they would have no effect there.
    var hasPauseOptions: Bool {
        !confirmedPauses.isEmpty || !restored.isEmpty || !failures.isEmpty
            || minimumPause != nil || context != nil || beforeFailure != nil || sensitivity != nil
    }
}

/// A Capture id: a ULID (26 Crockford base-32 characters), sorting by creation time, free of
/// locale and time zone.
enum DaemonCaptureID {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func make(at date: Date) -> String {
        var generator = SystemRandomNumberGenerator()
        return make(at: date, using: &generator)
    }

    static func make(at date: Date, using generator: inout some RandomNumberGenerator) -> String {
        let milliseconds = UInt64(max(0, date.timeIntervalSince1970 * 1000)) & 0xFFFF_FFFF_FFFF
        var characters: [Character] = []
        characters.reserveCapacity(26)
        for index in (0..<10).reversed() {
            characters.append(alphabet[Int((milliseconds >> UInt64(index * 5)) & 31)])
        }
        for _ in 0..<16 {
            characters.append(alphabet[Int(generator.next() & 31)])
        }
        return String(characters)
    }

    /// Only an id this store makes: an id never reaches outside the gallery.
    static func isValid(_ text: String) -> Bool {
        text.count == 26 && text.allSatisfy { alphabet.contains($0) }
    }
}

/// The gallery: one `<id>.trailcapture` package per Capture, newest first by id. Exports are
/// written beside it, never into a package.
struct DaemonCaptureStore: Sendable {
    private static let logger = TrailLogger(.daemon, "captures")

    let directory: URL
    let exportsDirectory: URL

    init(directory: URL, exportsDirectory: URL) {
        self.directory = directory
        self.exportsDirectory = exportsDirectory
    }

    func makePackage(createdAt: Date) throws -> (String, URL) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let captureID = DaemonCaptureID.make(at: createdAt)
        let folder = folder(captureID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return (captureID, folder)
    }

    func write(_ manifest: DaemonCaptureManifest) throws {
        try DaemonCaptureFormat.encoder().encode(manifest).write(
            to: folder(manifest.id).appendingPathComponent(DaemonCaptureFormat.manifestFilename),
            options: .atomic
        )
    }

    /// Writes the frame's artwork into the package and returns its manifest entry.
    func write(_ art: DaemonCaptureFrameArt, captureID: String) throws -> DaemonCaptureManifest.Frame {
        let folder = folder(captureID).appendingPathComponent(DaemonCaptureFormat.frameFolder, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var layers: [DaemonCaptureManifest.Frame.Layer] = []
        for (index, layer) in art.layers.enumerated() {
            let name = layer.role.rawValue.replacingOccurrences(of: "_", with: "-")
            let file = "\(DaemonCaptureFormat.frameFolder)/\(name)\(index == 0 ? "" : "-\(index + 1)").png"
            try layer.png.write(to: self.folder(captureID).appendingPathComponent(file), options: .atomic)
            layers.append(.init(
                role: layer.role.rawValue,
                maskPolarity: layer.maskPolarity?.rawValue,
                file: file,
                source: layer.sourceRect,
                destination: layer.destinationRect
            ))
        }
        return .init(
            size: art.frameSize,
            screenRect: art.displayRect,
            cornerRadii: art.cornerRadii,
            contentRotation: art.contentRotation,
            layers: layers
        )
    }

    /// The frame kept with a Capture, with its artwork read back; layers this reader does not
    /// know are left out.
    static func frameArt(_ manifest: DaemonCaptureManifest, folder: URL) -> DaemonCaptureFrameArt? {
        guard let frame = manifest.frame else { return nil }
        var layers: [DaemonCaptureFrameArt.Layer] = []
        for layer in frame.layers {
            guard let role = DeviceFrameLayerRole(rawValue: layer.role) else {
                logger.debug("Frame layer of an unknown role left out", ["capture": .id(manifest.id), "role": .private(layer.role)])
                continue
            }
            do {
                layers.append(.init(
                    role: role,
                    maskPolarity: layer.maskPolarity.flatMap(DeviceFrameMaskPolarity.init(rawValue:)),
                    sourceRect: layer.source,
                    destinationRect: layer.destination,
                    png: try Data(contentsOf: folder.appendingPathComponent(layer.file))
                ))
            } catch {
                logger.debug(
                    "Capture frame layer unreadable",
                    ["capture": .id(manifest.id), "error.type": .type(of: error)]
                )
                return nil
            }
        }
        return DaemonCaptureFrameArt(
            frameSize: frame.size,
            displayRect: frame.screenRect,
            cornerRadii: frame.cornerRadii,
            contentRotation: frame.contentRotation,
            layers: layers
        )
    }

    func folder(_ captureID: String) -> URL {
        directory.appendingPathComponent("\(captureID).\(DaemonCaptureFormat.packageExtension)", isDirectory: true)
    }

    /// A fresh folder for one export of `captureID`, outside its package.
    func makeExportFolder(_ captureID: String, exportID: UUID = UUID()) throws -> URL {
        guard DaemonCaptureID.isValid(captureID) else {
            throw TrailError(code: .invalidArgument, message: "Not a Capture id.", details: [.init(key: "captureId", value: captureID)])
        }
        let parent = exportsDirectory.appendingPathComponent(captureID, isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let folder = parent.appendingPathComponent(exportID.uuidString.lowercased(), isDirectory: true)
        // The directory itself reserves the attempt, including after its receipt ages out.
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch CocoaError.fileWriteFileExists {
            throw DaemonCaptureExports.duplicate
        }
        return folder
    }

    func manifest(_ captureID: String) throws -> DaemonCaptureManifest? {
        guard DaemonCaptureID.isValid(captureID) else { return nil }
        let folder = folder(captureID)
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return try Self.readGalleryPackage(folder)
    }

    /// Only the gallery uses the folder name to resolve a capture by ID. An external copy
    /// may have any name, but a gallery lookup must read the exact package it requested.
    private static func readGalleryPackage(_ folder: URL) throws -> DaemonCaptureManifest {
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw TrailError(code: .invalidArgument, message: "The gallery entry is not a capture folder.")
        }
        let manifest = try read(folder)
        guard folder.deletingPathExtension().lastPathComponent == manifest.id else {
            throw TrailError(code: .invalidArgument, message: "The folder name does not match the capture ID.")
        }
        return manifest
    }

    /// Every Capture on disk, newest first; a package this reader cannot open is skipped.
    func manifests() -> [DaemonCaptureManifest] {
        let packages: [URL]
        do {
            packages = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        } catch {
            Self.logger.debug("No gallery folder yet", ["error.type": .type(of: error)])
            return []
        }
        return packages
            .filter { $0.pathExtension == DaemonCaptureFormat.packageExtension }
            .compactMap { package in
                do {
                    return try Self.readGalleryPackage(package)
                } catch {
                    Self.logger.debug(
                        "Skipping a package this reader cannot open",
                        [
                            "capture.package": .private(package.lastPathComponent),
                            "error.type": .type(of: error),
                        ]
                    )
                    return nil
                }
            }
            .sorted { $0.id > $1.id }
    }

    func delete(_ captureID: String) throws {
        guard DaemonCaptureID.isValid(captureID) else {
            throw TrailError(
                code: .invalidArgument,
                message: "Not a Capture id.",
                details: [.init(key: "captureId", value: captureID)]
            )
        }
        try FileManager.default.removeItem(at: folder(captureID))
        let exports = exportsDirectory.appendingPathComponent(captureID, isDirectory: true)
        guard FileManager.default.fileExists(atPath: exports.path) else { return }
        do {
            try FileManager.default.removeItem(at: exports)
        } catch {
            Self.logger.debug(
                "Exports of a deleted Capture left",
                ["capture": .id(captureID), "error.type": .type(of: error)]
            )
        }
    }

    /// Reads a package's manifest: any version this reader knows, upgraded to the current model.
    /// A version written by a newer Trail is refused with `unsupportedCaptureFormat`.
    static func read(_ package: URL) throws -> DaemonCaptureManifest {
        let data = try Data(contentsOf: package.appendingPathComponent(DaemonCaptureFormat.manifestFilename))
        let header = try DaemonCaptureFormat.decoder().decode(Header.self, from: data)
        guard DaemonCaptureFormat.readable.contains(header.formatVersion) else {
            let writer = header.writer.map { "\($0.name) \($0.version)" } ?? "a newer Trail"
            throw TrailError(
                code: header.formatVersion > DaemonCaptureFormat.readable.upperBound
                    ? .unsupportedCaptureFormat : .invalidArgument,
                message: "The Capture was made by \(writer), in a format this Trail cannot read. Update Trail to open it.",
                details: [
                    .init(key: "formatVersion", value: String(header.formatVersion)),
                    .init(key: "readableFormatVersions", value: "\(DaemonCaptureFormat.readable.lowerBound)-\(DaemonCaptureFormat.readable.upperBound)"),
                ]
            )
        }
        // One decoder per version, each upgraded to the current model; only version 1 exists.
        let manifest = try DaemonCaptureFormat.decoder().decode(DaemonCaptureManifest.self, from: data)
        // The id names folders (gallery, exports): a package from elsewhere never reaches outside them.
        guard DaemonCaptureID.isValid(manifest.id) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Capture's id is not valid.",
                details: [.init(key: "captureId", value: manifest.id)]
            )
        }
        try validateFiles(manifest, in: package)
        try refuseSymlinks(in: package)
        return manifest
    }

    /// Trail never writes a symlink into a package; one from elsewhere could lead the daemon's
    /// writes (a redrawn preview) or deletes outside it, so a package holding any is refused.
    private static func refuseSymlinks(in package: URL) throws {
        let keys: [URLResourceKey] = [.isSymbolicLinkKey]
        guard let walk = FileManager.default.enumerator(at: package, includingPropertiesForKeys: keys) else { return }
        for case let url as URL in walk {
            let isLink: Bool
            do {
                isLink = try url.resourceValues(forKeys: Set(keys)).isSymbolicLink == true
            } catch {
                logger.debug("Package entry unreadable", ["error.type": .type(of: error)])
                isLink = true
            }
            guard !isLink else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The Capture package holds a symbolic link.",
                    details: [.init(key: "file", value: url.lastPathComponent)]
                )
            }
        }
    }

    /// Every file the manifest names stays inside the package: relative, no `..`, and no symlink
    /// leading out. A package from elsewhere never makes the daemon read outside it.
    private static func validateFiles(_ manifest: DaemonCaptureManifest, in package: URL) throws {
        var files: [String] = []
        if let image = manifest.image { files.append(image.file) }
        if let video = manifest.video { files.append(video.timeline); files += video.mediaFiles }
        if let frame = manifest.frame { files += frame.layers.map(\.file) }
        if let preview = manifest.preview {
            files.append(preview.file)
            files += [preview.thumbnail, preview.quickLook].compactMap { $0 }
        }
        let base = package.resolvingSymlinksInPath().standardizedFileURL
        let root = base.path + "/"
        for file in files {
            let components = file.split(separator: "/", omittingEmptySubsequences: false)
            // A file not written yet (a preview still drawing) resolves to itself, under the package.
            let resolved = base.appendingPathComponent(file).resolvingSymlinksInPath().standardizedFileURL.path
            guard !file.isEmpty, !file.hasPrefix("/"), !components.contains(".."), resolved.hasPrefix(root) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The Capture names a file outside its package.",
                    details: [.init(key: "file", value: file)]
                )
            }
        }
    }

    private struct Header: Decodable {
        let formatVersion: Int
        let writer: DaemonCaptureManifest.Writer?
    }
}

/// Which Capture: one in the gallery by id, or a package anywhere on this host by absolute path.
enum DaemonCaptureReference: Sendable, Hashable {
    case id(String)
    case path(URL)
}

/// A foldable's 3D view as a client drew it, `ageNanoseconds` before the request arrived.
struct DaemonTimedCaptureView: Sendable, Hashable {
    let ageNanoseconds: UInt64
    let view: DaemonCaptureView
}

/// Owns the Session lease for one video being recorded. The lease stays until the video stops
/// (its owner asks, the device stops or the daemon shuts down); stopping always closes the files.
///
/// A Session that ends under the video is not the video's end: where the device's provider can, the same video goes
/// on in the next Session (`resume(after:)`), and only a device that does not come back in time interrupts it.
actor DaemonVideoCaptureController {
    private static let logger = TrailLogger(.daemon, "captures")
    /// How long a device has to give its screen back before the video is interrupted, and the pause between tries.
    static let resumeWindow: Duration = .seconds(30)
    static let resumePause: Duration = .seconds(1)
    /// A part this long proves the screen is back: the next loss gets a whole window again. Shorter ones share it,
    /// so a screen that ends as soon as it opens does not keep the video trying forever.
    static let provenPart: Duration = .seconds(5)

    let captureID: String
    let deviceID: DeviceID
    let directory: URL

    private let store: DaemonCaptureStore
    private let runtimeService: DaemonRuntimeService
    private let owner: SessionOwnerRequest
    private let sound: Bool
    private let clock: any RuntimeClock
    private var recording: Recording
    /// The video's timeline: a recording that goes on after a lost Session writes on this same one.
    nonisolated let timeline: ScreenVideoTimeline
    /// The video without a Session: held open while `resuming` looks for the next one.
    private var held: (any ScreenVideoContinuation)?
    /// Why it has none, until the video goes on or ends.
    private var loss: TrailErrorCode?
    private var resuming: Task<Recording?, Never>?
    private var resumeDeadline: UInt64?
    private var stopRequested = false
    private var stopping: Task<DaemonCaptureStatus, Never>?
    private var manifest: DaemonCaptureManifest
    /// What the screen reader says while the video records; finished before the timeline closes.
    private var speech: DaemonVideoSpeechRecorder?
    private var scenarios = DaemonVideoScenarios()
    private var stopped: DaemonCaptureManifest?

    /// The video on one Session, and the lease that keeps it.
    private struct Recording: Sendable {
        let session: DaemonRuntimeService.OpenedSession
        let video: ScreenVideo

        static func open(
            runtimeService: DaemonRuntimeService,
            deviceID: DeviceID,
            owner: SessionOwnerRequest,
            directory: URL,
            sound: Bool,
            continuing: (any ScreenVideoContinuation)? = nil
        ) async throws -> Recording {
            let session = try await runtimeService.openSession(deviceID: deviceID, owner: owner)
            do {
                return Recording(
                    session: session,
                    video: try await session.handle.access.startScreenVideo(
                        directory: directory,
                        sound: sound,
                        continuing: continuing
                    )
                )
            } catch {
                await session.handle.close()
                throw error
            }
        }
    }

    private init(
        store: DaemonCaptureStore,
        runtimeService: DaemonRuntimeService,
        owner: SessionOwnerRequest,
        sound: Bool,
        clock: any RuntimeClock,
        recording: Recording,
        manifest: DaemonCaptureManifest,
        deviceID: DeviceID,
        directory: URL
    ) {
        self.store = store
        self.runtimeService = runtimeService
        self.owner = owner
        self.sound = sound
        self.clock = clock
        self.recording = recording
        self.timeline = recording.video.timeline
        self.manifest = manifest
        self.directory = directory
        self.deviceID = deviceID
        captureID = manifest.id
    }

    /// `manifest` is the video's, still without media; the package already exists.
    static func open(
        runtimeService: DaemonRuntimeService,
        store: DaemonCaptureStore,
        owner: SessionOwnerRequest,
        deviceID: DeviceID,
        manifest base: DaemonCaptureManifest,
        sound: Bool,
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) async throws -> DaemonVideoCaptureController {
        let directory = store.folder(base.id)
        // The recorder owns `video/`: its timeline and one folder of segments per panel, named
        // from there (the manifest names them from the package).
        let videoFolder = videoFolder(in: directory)
        try FileManager.default.createDirectory(at: videoFolder, withIntermediateDirectories: true)
        let recording = try await Recording.open(
            runtimeService: runtimeService,
            deviceID: deviceID,
            owner: owner,
            directory: videoFolder,
            sound: sound
        )
        // Sound does not stop the search for pauses: the plan keeps every stretch with sound.
        // Without an app, identical pictures and silence alone confirm a pause.
        if !base.device.foldable {
            recording.video.timeline.idleEvidence.enable(applicationID: base.app?.id)
        }
        var manifest = base
        manifest.video = .init(
            timeline: "\(DaemonCaptureFormat.videoFolder)/\(ScreenVideoRequest.timelineFilename)",
            endedAt: nil,
            durationNanoseconds: nil,
            segments: []
        )
        let controller = DaemonVideoCaptureController(
            store: store,
            runtimeService: runtimeService,
            owner: owner,
            sound: sound,
            clock: clock,
            recording: recording,
            manifest: manifest,
            deviceID: deviceID,
            directory: directory
        )
        do {
            try store.write(manifest)
        } catch {
            _ = await controller.stop()
            throw error
        }
        logger.debug(
            "Video started",
            ["capture": .id(manifest.id), "device": .public(deviceID)]
        )
        return controller
    }

    /// Keeps what the device's screen reader says on the video's timeline until the video stops:
    /// `batches` is the speech follower's stream for this device, `read` reads its journal by mark.
    func recordSpeech(
        _ batches: AsyncStream<[ScreenReaderUtterance]>,
        read: @escaping DaemonVideoSpeechRecorder.Read
    ) async {
        guard stopped == nil, !stopRequested, speech == nil else { return }
        let timeline = recording.video.timeline
        // The wall-clock time of the video's first instant: speech carries wall-clock times.
        let elapsed = timeline.offset(ContinuousRuntimeClock().now())
        let zero = Date(timeIntervalSinceNow: -Double(elapsed) / 1_000_000_000)
        let recorder = DaemonVideoSpeechRecorder(zero: zero, read: read) { event in
            timeline.append(event)
        }
        // Kept before the await: a stop that comes meanwhile finishes it, and a finished recorder
        // never starts following.
        speech = recorder
        await recorder.start(batches)
    }

    func recordScenario(_ run: ScenarioRun, at time: UInt64, joining: Bool = false) {
        guard stopped == nil, !stopRequested else { return }
        let timeline = recording.video.timeline
        guard joining || time >= timeline.startedAtMonotonicNanoseconds else { return }
        scenarios.observe(run, at: timeline.offset(time), joining: joining)
    }

    /// Puts a client's 3D views on the timeline, each at its time on the video's clock (now less
    /// its age). Nothing once stopped; returns how many were written.
    func append(_ views: [DaemonTimedCaptureView]) -> Int {
        guard stopped == nil else { return 0 }
        let timeline = recording.video.timeline
        let now = timeline.offset(ContinuousRuntimeClock().now())
        for timed in views {
            timeline.append(ScreenVideoEvent(
                t: now > timed.ageNanoseconds ? now - timed.ageNanoseconds : 0,
                kind: .view,
                hingeAngleDegrees: timed.view.hingeAngleDegrees,
                rotation: timed.view.rotation,
                foldTurnShare: timed.view.foldTurnShare
            ))
        }
        return views.count
    }

    private static func videoFolder(in directory: URL) -> URL {
        directory.appendingPathComponent(DaemonCaptureFormat.videoFolder, isDirectory: true)
    }

    /// Waits until the Session or the screen stream ends under the video; nil once the video is stopped.
    func termination() async -> ScreenVideoTermination? {
        guard stopped == nil, !stopRequested else { return nil }
        return await recording.video.termination()
    }

    /// Goes on with the video in the device's next Session, from a new segment of the same package. False when this
    /// device's recordings cannot continue or it did not give its screen back in time: the video is then over, and
    /// its owner calls `stop(interrupted: true)`.
    func resume(after termination: ScreenVideoTermination) async -> Bool {
        guard stopped == nil, !stopRequested else { return false }
        loss = termination.error.code
        guard let continuation = termination.continuation else { return false }
        let now = clock.now()
        let lived = continuation.endNanoseconds - min(continuation.endNanoseconds, recording.video.startNanoseconds)
        let deadline: UInt64
        if let resumeDeadline, lived < monotonicDeadline(after: Self.provenPart, from: 0) {
            deadline = resumeDeadline
        } else {
            deadline = monotonicDeadline(after: Self.resumeWindow, from: now)
        }
        resumeDeadline = deadline
        Self.logger.debug(
            "Video lost its Session; going on in the next one",
            [
                "capture": .id(captureID),
                "error.code": .public(termination.error.code),
                "recorded.ms": .public(continuation.endNanoseconds / 1_000_000),
            ]
        )
        let lost = recording.session
        let task = Task { [self] in
            await lost.handle.close()
            return await openNext(continuing: continuation, deadline: deadline)
        }
        held = continuation
        resuming = task
        let next = await task.value
        // A stop that came meanwhile waits for the same task and closes whatever it left.
        guard !stopRequested else { return false }
        resuming = nil
        guard let next else { return false }
        goOn(with: next, after: continuation)
        return true
    }

    /// The video has a Session again: what it lost stays written, never hidden.
    private func goOn(with next: Recording, after continuation: any ScreenVideoContinuation) {
        let lost = continuation.endNanoseconds
        let gap = max(next.video.startNanoseconds, lost) - lost
        interrupt(at: lost, for: gap)
        held = nil
        recording = next
        // Written now: a daemon that dies before the stop must not leave the stretch untold.
        do {
            try store.write(manifest)
        } catch {
            Self.logger.debug(
                "Video manifest could not be written after an interruption",
                ["capture": .id(captureID), "error.type": .type(of: error)]
            )
        }
        Self.logger.debug(
            "Video goes on",
            ["capture": .id(captureID), "gap.ms": .public(gap / 1_000_000)]
        )
    }

    private func interrupt(at start: UInt64, for duration: UInt64?) {
        // Read before the write: one statement doing both accesses `manifest` twice at once, which traps.
        var interruptions = manifest.video?.interruptions ?? []
        interruptions.append(.init(
            startNanoseconds: start,
            durationNanoseconds: duration,
            code: (loss ?? .hostTransportUnavailable).rawValue
        ))
        manifest.video?.interruptions = interruptions
        loss = nil
    }

    private nonisolated func openNext(
        continuing continuation: any ScreenVideoContinuation,
        deadline: UInt64
    ) async -> Recording? {
        while !Task.isCancelled {
            do {
                return try await Recording.open(
                    runtimeService: runtimeService,
                    deviceID: deviceID,
                    owner: owner,
                    directory: Self.videoFolder(in: directory),
                    sound: sound,
                    continuing: continuation
                )
            } catch {
                Self.logger.debug(
                    "The video's device did not give its screen back yet",
                    ["capture": .id(captureID), "error.type": .type(of: error), "error": .error(error)]
                )
            }
            do {
                let next = monotonicDeadline(after: Self.resumePause, from: clock.now())
                guard next < deadline else { return nil }
                try await clock.sleep(untilMonotonicNanoseconds: next)
            } catch {
                Self.logger.debug("Video stopped before its device came back", ["capture": .id(captureID)])
                return nil
            }
        }
        return nil
    }

    func status() -> DaemonCaptureStatus {
        if let stopped {
            return DaemonCaptureStatus(resting: stopped, directory: directory)
        }
        return DaemonCaptureStatus(
            manifest: manifest,
            phase: .recording,
            directory: directory
        )
    }

    /// Stops recording, closes the files, writes the final manifest and releases the Session.
    /// When `interrupted` is true (stream lost or taken mid-recording), `endedAt` stays nil so
    /// the Capture rests as `.interrupted` while keeping any finalized segments readable.
    /// So it does when the video is stopped while its device is away. Idempotent: the first call decides, and the
    /// ones that come while it closes the files wait for it.
    func stop(interrupted: Bool = false) async -> DaemonCaptureStatus {
        if let stopping { return await stopping.value }
        stopRequested = true
        let task = Task { await finish(interrupted: interrupted) }
        stopping = task
        return await task.value
    }

    private func finish(interrupted ended: Bool) async -> DaemonCaptureStatus {
        if let resuming {
            resuming.cancel()
            let next = await resuming.value
            if self.resuming != nil {
                self.resuming = nil
                if let next, let held { goOn(with: next, after: held) }
            }
        }
        if stopped == nil {
            var spoke = false
            if let speech {
                self.speech = nil
                spoke = await speech.finish(deviceAway: held != nil || loss != nil) > 0
            }
            let interrupted = ended || held != nil || loss != nil
            let media = if let held { await held.finish() } else { await recording.video.stop() }
            if interrupted { interrupt(at: media.durationNanoseconds, for: nil) }
            var final = manifest
            if !interrupted {
                final.video?.endedAt = Date()
            }
            final.video?.durationNanoseconds = media.durationNanoseconds
            let steps = scenarios.steps(through: media.durationNanoseconds)
            final.video?.scenarioSteps = steps.isEmpty ? nil : steps
            if case .recorded(let track) = media.sound {
                final.video?.sound = .recorded(ScreenAudioTrack(
                    file: "\(DaemonCaptureFormat.videoFolder)/\(track.file)",
                    startNanoseconds: track.startNanoseconds,
                    codec: track.codec,
                    sampleRate: track.sampleRate,
                    channels: track.channels,
                    byteCount: track.byteCount,
                    durationNanoseconds: track.durationNanoseconds,
                    gaps: track.gaps,
                    gapsTruncated: track.gapsTruncated
                ))
            } else {
                final.video?.sound = media.sound
            }
            // The recorder names files inside `video/`; the manifest names them from the package.
            final.video?.segments = media.segments.map { segment in
                ScreenVideoSegment(
                    panel: segment.panel,
                    file: "\(DaemonCaptureFormat.videoFolder)/\(segment.file)",
                    pixelSize: segment.pixelSize,
                    codec: segment.codec,
                    startNanoseconds: segment.startNanoseconds,
                    frames: segment.frames,
                    skippedFrames: segment.skippedFrames,
                    byteCount: segment.byteCount,
                    identicalFrames: segment.identicalFrames
                )
            }
            // What the reader said, as captions, read once from the timeline now that it is closed.
            if spoke, let video = final.video {
                let captions = DaemonVideoCaptions.read(video, directory: directory)
                final.video?.captions = captions.isEmpty ? nil : captions
            }
            // Pauses are visual evidence. Whether a pause with sound is silent is decided when
            // the plan reads the sound, never here.
            if !interrupted {
                let pauses = recording.video.timeline.idleEvidence.intervals
                if !pauses.isEmpty { final.video?.observedPauses = pauses }
            }
            stopped = final
            do {
                try store.write(final)
            } catch {
                Self.logger.debug(
                    "Video manifest could not be written at stop",
                    [
                        "capture": .id(captureID),
                        "error.type": .type(of: error),
                    ]
                )
            }
            await recording.session.handle.close()
            Self.logger.debug(
                interrupted ? "Video interrupted" : "Video stopped",
                [
                    "capture": .id(captureID),
                    "segments": .public(media.segments.count),
                    "elapsed.ms": .public(media.durationNanoseconds / 1_000_000),
                ]
            )
        }
        return status()
    }

    /// Keeps what was learned after the video began (app details, preview) in the manifest it
    /// will write.
    func update(_ change: @Sendable (inout DaemonCaptureManifest) -> Void) {
        if stopped != nil { change(&stopped!) } else { change(&manifest) }
    }
}
