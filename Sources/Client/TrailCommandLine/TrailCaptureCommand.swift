import ArgumentParser
#if canImport(Darwin)
import Darwin
#endif
import Foundation
import TrailClient

struct CaptureCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "capture",
        abstract: "Capture the device into the gallery: an image or a video, then list, show, export, import or delete.",
        discussion: "A Capture keeps the screen raw (every panel as its native buffer lies) with how the device was: geometry, fold, the 3D view a client drew and, for a video, a timeline of actions. Frame, background, proportion and touches belong to export, framed or not. The desktop shows the same gallery.",
        subcommands: [
            CaptureImageCommand.self,
            CaptureVideoCommand.self,
            CaptureListCommand.self,
            CaptureShowCommand.self,
            CaptureImportCommand.self,
            CaptureExportCommand.self,
            CaptureDeleteCommand.self,
            CaptureSettingsCommand.self,
        ]
    )

    static func describe(_ capture: Capture) -> String {
        var lines = ["\(capture.captureID)  \(capture.kind.rawValue)  \(capture.phase.rawValue)  \(capture.name)"]
        if let applicationID = capture.applicationID { lines.append("  app \(applicationID)") }
        lines.append("  \(capture.path)")
        if let image = capture.image {
            lines.append("  \(image.file)  \(image.width)x\(image.height)")
        }
        if let video = capture.video {
            let duration = video.durationMilliseconds.map { String(format: "%.1f s", Double($0) / 1000) } ?? "—"
            let bytes = video.segments.reduce(0) { $0 + $1.byteCount }
            lines.append("  \(duration)  \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))")
            lines.append("  sound \(video.sound.summary)")
            for interruption in video.interruptions ?? [] { lines.append("  \(interruption.summary)") }
            for segment in video.segments {
                lines.append(
                    "  \(segment.file)  \(segment.width)x\(segment.height) \(segment.codec)  from \(segment.startMilliseconds) ms  \(segment.frames) frames"
                )
            }
        }
        if let preview = capture.preview { lines.append("  preview \(preview)") }
        for receipt in capture.exports ?? [] { lines.append("  \(receipt.summary)") }
        return lines.joined(separator: "\n")
    }

    /// A `.trailcapture` package by path (it names one, or holds a `/`), else a gallery id or a
    /// unique prefix of one, in any case.
    static func reference(_ argument: String, environment: TrailCommandEnvironment) async throws -> CaptureReference {
        if argument.hasSuffix(".trailcapture") || argument.hasSuffix(".trailcapture/") || argument.contains("/") {
            return .path(URL(fileURLWithPath: argument, relativeTo: environment.currentDirectory).standardizedFileURL.path)
        }
        let prefix = argument.uppercased()
        if prefix.count == 26 { return .id(prefix) }
        let matches = try await environment.listCaptures(nil, nil).captures.filter { $0.captureID.hasPrefix(prefix) }
        guard matches.count == 1, let match = matches.first else {
            throw TrailClientError(
                code: .invalidArgument,
                message: matches.isEmpty ? "No Capture id starts with that." : "More than one Capture id starts with that; give more characters.",
                details: [.init(key: "captureId", value: argument)]
            )
        }
        return .id(match.captureID)
    }
}

/// How an export looks, the same choices the desktop offers.
struct CaptureExportFlags: ParsableArguments {
    @Flag(inversion: .prefixedNo, help: "The device's frame around the screen (a foldable shows its 3D model).")
    var framed = true

    @Option(name: .long, help: "Behind the device: #RRGGBB, or none (images only).")
    var background: String?

    @Option(name: .long, help: "Proportion: square, portrait (9:16), fourByFive or landscape (16:9).")
    var aspect: CaptureAspect?

    @Flag(inversion: .prefixedNo, help: "A video's touches over the screen.")
    var touches = true

    @Option(name: .long, help: "The touches' color, #RRGGBB.")
    var touchColor: String?

    @Option(name: .long, help: "A video's codec: hevc (smaller) or h264 (plays everywhere).")
    var codec: CaptureCodec?

    @Flag(inversion: .prefixedNo, help: "A video's screen reader speech, drawn at the bottom and as subtitles the player can show.")
    var captions = true

    @Option(
        name: .long,
        help: "A video's pauses, where the screen stands still in silence for 2 s or more: skip (default), keep, or speed-up (4×). Half a second at each end always plays; sound is never cut."
    )
    var pauses: CapturePauses?

    var options: CaptureExportOptions {
        CaptureExportOptions(
            framed: framed,
            background: background,
            aspect: aspect,
            touches: touches,
            touchColor: touchColor,
            codec: codec,
            captions: captions,
            pauses: pauses
        )
    }
}

extension CaptureAspect: ExpressibleByArgument {}
extension CaptureCodec: ExpressibleByArgument {}
extension CaptureKind: ExpressibleByArgument {}

/// `skip`, `keep` or `speed-up` on the command line (`speedUp` on the wire and in MCP).
extension CapturePauses: ExpressibleByArgument {
    public init?(argument: String) {
        switch argument {
        case "skip": self = .skip
        case "keep": self = .keep
        case "speed-up": self = .speedUp
        default: return nil
        }
    }

    public static var allValueStrings: [String] { ["skip", "keep", "speed-up"] }
}

struct CaptureImageCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "image",
        abstract: "Capture the screen into the gallery; with --output, also export it there."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "The app the image is of (bundle id); else the one focused on screen.")
    var app: String?

    @Option(name: .long, help: "Also export the image to this PNG path.")
    var output: String?

    @Flag(name: .long, help: "Replace an existing output file.")
    var force = false

    @OptionGroup var style: CaptureExportFlags

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let device = device
        let app = app
        let output = output
        let force = force
        let options = style.options
        let json = json
        try await runCommand(command: "capture.image", json: json) { environment, printer in
            let selected = try await selectDevice(explicitDeviceID: device, environment: environment, output: printer)
            let result = try await withTrailProgress(environment: environment, json: json, stage: "Capturing…") {
                try await environment.startCapture(selected.deviceID, .image, app, nil)
            }
            var export: CaptureExport?
            if let output {
                export = try await CaptureExportCommand.write(
                    reference: .id(result.capture.captureID),
                    options: options,
                    output: output,
                    force: force,
                    environment: environment,
                    json: json
                )
            }
            try printer.success(
                command: "capture.image",
                payload: CaptureCommandResult(capture: result.capture, export: export),
                json: json,
                human: CaptureCommand.describe(result.capture) + (export.map {
                    "\nExported to \($0.path)" + CaptureExportCommand.receiptLine($0)
                } ?? "")
            )
        }
    }
}

struct CaptureVideoCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "video",
        abstract: "Record the screen into the gallery until stopped.",
        subcommands: [CaptureVideoStartCommand.self, CaptureVideoStopCommand.self]
    )
}

struct CaptureVideoStartCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "start",
        abstract: "Start recording the device's screen (one video per device)."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "The app the video is of (bundle id); else the one focused on screen.")
    var app: String?

    @Option(name: .long, help: "on|off: record the device's sound for this video; else the capture settings decide.")
    var deviceSound: CaptureSwitch?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let device = device
        let app = app
        let deviceSound = deviceSound.map { $0 == .on }
        let json = json
        try await runCommand(command: "capture.video.start", json: json) { environment, printer in
            let selected = try await selectDevice(explicitDeviceID: device, environment: environment, output: printer)
            let result = try await environment.startCapture(selected.deviceID, .video, app, deviceSound)
            var human = "Recording \(result.capture.captureID) on \(result.capture.deviceName ?? result.capture.deviceID ?? "the device")\nStop with: trail capture video stop \(result.capture.captureID)"
            for advice in result.soundAdvice ?? [] { human += "\n\(advice.text(for: .cli))" }
            try printer.success(
                command: "capture.video.start",
                payload: result,
                json: json,
                human: human
            )
        }
    }
}

struct CaptureVideoStopCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stop",
        abstract: "Stop a video and close its files."
    )

    @Argument(help: "The Capture id `trail capture video start` printed.")
    var captureID: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let captureID = captureID
        let json = json
        try await runCommand(command: "capture.video.stop", json: json) { environment, printer in
            let result = try await environment.stopCapture(captureID)
            var human = CaptureCommand.describe(result.capture)
            for advice in result.soundAdvice ?? [] { human += "\n\(advice.text(for: .cli))" }
            try printer.success(
                command: "capture.video.stop",
                payload: result,
                json: json,
                human: human
            )
        }
    }
}

struct CaptureListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List the gallery, newest first."
    )

    @Option(name: .long, help: "Only this device's Captures (device ID, short reference or exact name).")
    var device: String?

    @Option(name: .long, help: "Only images or only videos.")
    var kind: CaptureKind?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let device = device
        let kind = kind
        let json = json
        try await runCommand(command: "capture.list", json: json) { environment, printer in
            let result = try await environment.listCaptures(device, kind)
            let captures = result.captures.map { capture in
                var entry = capture
                entry.exports = nil
                return entry
            }
            try printer.success(
                command: "capture.list",
                payload: CaptureListResult(captures: captures, metadata: result.metadata),
                json: json,
                human: captures.isEmpty
                    ? "No Captures."
                    : captures.map(CaptureCommand.describe).joined(separator: "\n\n")
            )
        }
    }
}

struct CaptureShowCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show a Capture's files, audio gaps and recent exports by ID or .trailcapture path."
    )

    @Argument(help: "A Capture id (or a unique start of one), or the path of a .trailcapture package.")
    var capture: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let argument = capture
        let json = json
        try await runCommand(command: "capture.show", json: json) { environment, printer in
            let capture = try await environment.readCapture(CaptureCommand.reference(argument, environment: environment)).capture
            try printer.success(
                command: "capture.show",
                payload: capture,
                json: json,
                human: CaptureCommand.describe(capture)
            )
        }
    }
}

struct CaptureImportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "import",
        abstract: "Copy a .trailcapture package into the gallery, keeping its id.",
        discussion: "A package whose id the gallery already holds is not copied; the gallery's is shown."
    )

    @Argument(help: "The path of a .trailcapture package.")
    var path: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let path = path
        let json = json
        try await runCommand(command: "capture.import", json: json) { environment, printer in
            let package = URL(fileURLWithPath: path, relativeTo: environment.currentDirectory).standardizedFileURL.path
            let result = try await environment.importCapture(package)
            try printer.success(
                command: "capture.import",
                payload: result,
                json: json,
                human: (result.imported ? "Imported\n" : "Already in the gallery\n") + CaptureCommand.describe(result.capture)
            )
        }
    }
}

struct CaptureExportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "export",
        abstract: "Export a Capture: an image as PNG, a video as MP4, framed or not.",
        discussion: "Framed puts the device's frame around the screen (a foldable always shows its 3D model) on the background, in the proportion, with a video's touches. Without --output the file stays beside the gallery, named after the Capture."
    )

    @Argument(help: "A Capture id (or a unique start of one), or the path of a .trailcapture package.")
    var capture: String

    @Option(name: .long, help: "Copy the export to this path.")
    var output: String?

    @Flag(name: .long, help: "Replace an existing output file.")
    var force = false

    @OptionGroup var style: CaptureExportFlags

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let argument = capture
        let output = output
        let force = force
        let options = style.options
        let json = json
        try await runCommand(command: "capture.export", json: json) { environment, printer in
            let export = try await Self.write(
                reference: CaptureCommand.reference(argument, environment: environment),
                options: options,
                output: output,
                force: force,
                environment: environment,
                json: json
            )
            try printer.success(
                command: "capture.export",
                payload: export,
                json: json,
                human: Self.describe(export)
            )
        }
    }

    /// Exports through the daemon and, with `output`, copies the file there.
    static func write(
        reference: CaptureReference,
        options: CaptureExportOptions,
        output: String?,
        force: Bool,
        environment: TrailCommandEnvironment,
        json: Bool
    ) async throws -> CaptureExport {
        let destination = try output.map { try absoluteOutputURL($0, relativeTo: environment.currentDirectory) }
        // Avoid rendering a new gallery file for a known conflict. Publication still enforces
        // exclusive creation if another writer claims the path during rendering.
        if let destination, !force, FileManager.default.fileExists(atPath: destination.path) {
            throw TrailScreenshotFile.alreadyExists(destination)
        }
        let result = try await withTrailProgress(environment: environment, json: json, stage: "Exporting…") {
            try await environment.exportCapture(reference, options)
        }
        let export = result.export
        guard let destination else { return export }
        try copy(URL(fileURLWithPath: export.path), to: destination, force: force)
        return CaptureExport(
            captureID: export.captureID,
            kind: export.kind,
            path: destination.path,
            width: export.width,
            height: export.height,
            byteCount: export.byteCount,
            codec: export.codec,
            durationMilliseconds: export.durationMilliseconds,
            frames: export.frames,
            captions: export.captions,
            exportID: export.exportID
        )
    }

    static func copy(_ source: URL, to destination: URL, force: Bool) throws {
        #if canImport(Darwin)
        // A same-volume clone shares the blocks until either file changes. It never replaces
        // an existing destination. Other volumes and replacements use the atomic writer.
        let descriptor = open(source.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        if descriptor >= 0 {
            defer { _ = close(descriptor) }
            var info = stat()
            if fstat(descriptor, &info) == 0, info.st_mode & Darwin.S_IFMT == Darwin.S_IFREG,
               fclonefileat(descriptor, AT_FDCWD, destination.path, 0) == 0 {
                return
            }
        }
        #endif
        let data: Data
        do {
            data = try Data(contentsOf: source, options: .mappedIfSafe)
        } catch {
            throw TrailClientError(
                code: .internal,
                message: "The export could not be read to copy it.",
                details: [.init(key: "path", value: source.path)]
            )
        }
        try TrailScreenshotFile.write(data, to: destination, overwrite: force)
    }

    static func describe(_ export: CaptureExport) -> String {
        var line = "\(export.width)x\(export.height)"
        if let codec = export.codec { line += " \(codec.rawValue)" }
        if let duration = export.durationMilliseconds { line += String(format: "  %.1f s", Double(duration) / 1000) }
        line += "  \(ByteCountFormatter.string(fromByteCount: Int64(export.byteCount), countStyle: .file))"
        var text = "\(export.path)\n\(line)" + receiptLine(export)
        if export.captions == true { text += "\nScreen reader captions: drawn and subtitle track" }
        return text
    }

    static func receiptLine(_ export: CaptureExport) -> String {
        export.exportID.map { "\nExport \($0)  completed" } ?? ""
    }
}

struct CaptureDeleteCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete Captures and their files."
    )

    @Argument(help: "The Capture ids.")
    var captureIDs: [String]

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let captureIDs = captureIDs
        let json = json
        try await runCommand(command: "capture.delete", json: json) { environment, printer in
            let result = try await environment.deleteCaptures(captureIDs)
            try printer.success(
                command: "capture.delete",
                payload: result,
                json: json,
                human: result.deleted.isEmpty ? "Nothing deleted." : "Deleted \(result.deleted.joined(separator: ", "))"
            )
        }
    }
}

private struct CaptureCommandResult: Encodable {
    let capture: Capture
    let export: CaptureExport?
}
