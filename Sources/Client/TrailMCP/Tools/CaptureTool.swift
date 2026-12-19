import Foundation
import TrailLogging
import MCP
import TrailClient

/// The gallery, as the desktop and the CLI use it: capture an image or record a video, list,
/// export framed or not, delete.
enum CaptureTool {
    private static let toolName = "trail_capture"

    private static let exportKeys: Set<String> = [
        "framed", "background", "aspect", "touches", "touchColor", "codec", "captions",
        "mode", "confirmedPauses", "restored", "failures", "minimumPauseMilliseconds",
        "contextMilliseconds", "beforeFailureMilliseconds", "compact", "sensitivity",
    ]

    /// Published as separate tools so each one's annotations hold for every operation it accepts.
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID), discriminator: "action",
            into: [
                .readOnly(
                    name: "list_captures",
                    title: "List Captures",
                    description: "Lists the Captures in the gallery the desktop shows, newest first. Filter by deviceId or kind (image, video). Read one with get_capture.",
                    operations: ["list"],
                    removedProperties: exportKeys.union(["applicationId", "deviceSound", "captureId", "captureIds", "path"]),
                    outputSchema: outputSchemas.gallery
                ),
                .readOnly(
                    name: "get_capture",
                    title: "Get a Capture",
                    description: "Reads a Capture by captureId or absolute .trailcapture path. Shows audio gaps and recent exports with their IDs, progress and completed files. Find Capture IDs with list_captures.",
                    operations: ["show"],
                    removedProperties: exportKeys.union(["applicationId", "deviceSound", "captureIds", "kind"]),
                    outputSchema: outputSchemas.gallery
                ),
                .mutating(
                    name: "capture_screen",
                    title: "Capture the screen",
                    description: "Keeps the screen in the gallery. Action `image` captures it and returns it; `start_video` records it until `stop_video` (by captureId; one video per device, it keeps recording across calls); `deviceSound` true or false overrides, for this video, whether it records the device's sound (see get_capture_settings). To only look at the screen without saving, use take_screenshot.",
                    operations: ["image", "start_video", "stop_video"],
                    destructive: false,
                    idempotent: false,
                    removedProperties: exportKeys.union(["captureIds", "kind", "path"]),
                    outputSchema: outputSchemas.gallery
                ),
                .mutating(
                    name: "transfer_capture",
                    title: "Import or export a Capture",
                    description: """
                    `import` copies the package at path into the gallery, keeping its id. `export` writes a PNG or MP4 by captureId or path. \
                    Framing, touches and screen reader captions are on by default. Foldable videos require framing. \
                    Original timing is the default. Sound is never cut: only silent stretches of a pause are edited. For detected idle sections, smart trims, accelerated plays at 4× and highlights can trim more. Use compact to target smaller files with any mode. \
                    Pause options need a mode other than original: confirmedPauses, restored, failures, sensitivity, minimumPauseMilliseconds (default 2000), contextMilliseconds (500 per side, half in highlights), beforeFailureMilliseconds (10000). \
                    Give times in milliseconds from the original start. Ranges exclude the end. Check edits and scenarioSteps for source and output times.
                    """,
                    operations: ["import", "export"],
                    destructive: false,
                    idempotent: false,
                    removedProperties: ["applicationId", "deviceSound", "captureIds", "kind"]
                ),
                .mutating(
                    name: "delete_capture",
                    title: "Delete Captures",
                    description: "Deletes Captures (captureIds) from the gallery the desktop shows. A deleted Capture does not come back: delete only what the user asked to remove.",
                    operations: ["delete"],
                    destructive: true,
                    idempotent: true,
                    removedProperties: exportKeys.union(["applicationId", "deviceSound", "captureId", "path", "kind"]),
                    outputSchema: outputSchemas.gallery
                ),
            ]
        )
    }

    static func unsplitDefinitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: toolName,
                    title: "Capture",
                    description: "Keeps the device in the gallery the desktop shows. Action `image` captures the screen and returns it; `start_video` records the screen until `stop_video` (by captureId; one video per device, it keeps recording across calls); `list` returns Captures newest first (filter by deviceId, kind); `show` reads one Capture by captureId or by `path` (an absolute path to a `.trailcapture` package anywhere on this Mac); `import` copies the package at `path` into the gallery, keeping its id (`imported` false when it was already there); `export` writes a Capture (by captureId or `path`) as PNG (image) or MP4 (video) and returns its file: `framed` (default true) puts the device's frame around the screen (a foldable always shows its 3D model) on `background` (#RRGGBB, or none for an image), in `aspect` (square, portrait, fourByFive, landscape), with a video's `touches` (default true) in `touchColor`, encoded with `codec` (hevc or h264), with the screen reader's speech drawn and as subtitles (`captions`, default true); unframed is the screen upright as drawn (not for a foldable's video). `delete` removes captureIds. To only look at the screen without saving, use take_screenshot.",
                    inputSchema: inputSchema,
                    annotations: nil,
                    outputSchema: outputSchemas.transfer
                ),
                handler: { arguments in
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        Arguments.self,
                        from: arguments,
                        allowedKeys: exportKeys.union([
                            "action", "deviceId", "applicationId", "deviceSound", "captureId", "captureIds", "path", "kind",
                        ])
                    )
                    if decoded.action != .export, let key = exportKeys.intersection(arguments.keys).sorted().first {
                        throw TrailMCPArgumentError(message: "Argument \(key) requires action export.")
                    }
                    for key in ["confirmedPauses", "restored"] {
                        guard case .array(let ranges)? = arguments[key] else { continue }
                        for (index, range) in ranges.enumerated() {
                            _ = try TrailMCPArgumentDecoder.object(
                                range,
                                field: "\(key)[\(index)]",
                                allowedKeys: ["startMilliseconds", "endMilliseconds"]
                            )
                        }
                    }
                    switch decoded.action {
                    case .image:
                        let deviceID = try TrailMCPToolSupport.selectedDevice(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID,
                            client: client
                        )
                        let result = try await client.startCapture(
                            deviceID: deviceID,
                            kind: .image,
                            applicationID: decoded.applicationID,
                            deviceSound: nil
                        )
                        let output = Output(captures: [result.capture], metadata: result.metadata)
                        let text = "Captured \(result.capture.captureID) at \(result.capture.path)."
                        if let image = result.capture.image, let png = readFile(result.capture.url(image.file)) {
                            return try TrailMCPResult.image(
                                text: text,
                                png: png,
                                output: try encoded(output),
                                additionalContent: [TrailMCPStateResources.link(to: result.capture)]
                            )
                        }
                        return try respond(text: text, output: output)
                    case .videoStart:
                        let deviceID = try TrailMCPToolSupport.selectedDevice(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID,
                            client: client
                        )
                        let result = try await client.startCapture(
                            deviceID: deviceID,
                            kind: .video,
                            applicationID: decoded.applicationID,
                            deviceSound: decoded.deviceSound
                        )
                        let notes = result.soundAdvice?.map { $0.text(for: .mcp) }
                        return try respond(
                            text: (["Recording \(result.capture.captureID)."] + (notes ?? [])).joined(separator: " "),
                            output: Output(captures: [result.capture], notes: notes, metadata: result.metadata)
                        )
                    case .videoStop:
                        let result = try await client.stopCapture(captureID: try required(decoded.captureID))
                        let notes = result.soundAdvice?.map { $0.text(for: .mcp) }
                        return try respond(
                            text: ([stopText(result.capture)
                                + soundText(result.capture) + interruptionText(result.capture)] + (notes ?? [])).joined(separator: " "),
                            output: Output(captures: [result.capture], notes: notes, metadata: result.metadata)
                        )
                    case .list:
                        let result = try await client.listCaptures(deviceID: decoded.deviceID, kind: decoded.kind)
                        let captures = result.captures.map { capture in
                            var entry = capture
                            entry.exports = nil
                            return entry
                        }
                        return try respond(
                            text: "\(result.captures.count) Capture(s).",
                            output: Output(captures: captures, metadata: result.metadata)
                        )
                    case .show:
                        let result = try await client.readCapture(try reference(decoded))
                        let receipts = result.capture.exports?.prefix(3).map(\.summary) ?? []
                        return try respond(
                            text: (["\(result.capture.captureID) at \(result.capture.path)." + soundText(result.capture)]
                                + receipts).joined(separator: " "),
                            output: Output(captures: [result.capture], metadata: result.metadata)
                        )
                    case .import:
                        guard let path = decoded.path, !path.isEmpty else {
                            throw TrailMCPArgumentError(message: "Missing required argument: path.")
                        }
                        let result = try await client.importCapture(path: path)
                        return try respond(
                            text: result.imported
                                ? "Imported \(result.capture.captureID) into the gallery."
                                : "The gallery already holds \(result.capture.captureID); nothing copied.",
                            output: Output(captures: [result.capture], imported: result.imported, metadata: result.metadata)
                        )
                    case .export:
                        let result = try await client.exportCapture(
                            try reference(decoded),
                            options: CaptureExportOptions(
                                framed: decoded.framed,
                                background: decoded.background,
                                aspect: decoded.aspect,
                                touches: decoded.touches,
                                touchColor: decoded.touchColor,
                                codec: decoded.codec,
                                captions: decoded.captions,
                                mode: decoded.mode,
                                confirmedPauses: decoded.confirmedPauses,
                                restored: decoded.restored,
                                failures: decoded.failures,
                                minimumPauseMilliseconds: decoded.minimumPauseMilliseconds,
                                contextMilliseconds: decoded.contextMilliseconds,
                                beforeFailureMilliseconds: decoded.beforeFailureMilliseconds,
                                compact: decoded.compact,
                                sensitivity: decoded.sensitivity
                            )
                        )
                        let output = Output(captures: [], export: result.export, metadata: result.metadata)
                        let summaries: [String?] = [
                            "Exported \(result.export.captureID) to \(result.export.path).",
                            result.export.exportID.map { "Export \($0) completed." },
                            result.export.sizeSummary,
                            result.export.editSummary,
                            result.export.scenarioSummary,
                            result.export.captions == true ? "It shows the screen reader's speech drawn and as subtitles." : nil,
                        ]
                        let text = summaries.compactMap { $0 }.joined(separator: "\n")
                        if result.export.kind == .image, let png = readFile(URL(fileURLWithPath: result.export.path)) {
                            return try TrailMCPResult.image(text: text, png: png, output: try encoded(output))
                        }
                        return try respond(text: text, output: output)
                    case .delete:
                        let ids = decoded.captureIDs ?? decoded.captureID.map { [$0] } ?? []
                        guard !ids.isEmpty else {
                            throw TrailMCPArgumentError(message: "Missing required argument: captureIds.")
                        }
                        let result = try await client.deleteCaptures(captureIDs: ids)
                        return try respond(
                            text: "Deleted \(result.deleted.count) Capture(s).",
                            output: Output(captures: [], deleted: result.deleted, metadata: result.metadata)
                        )
                    }
                }
            )
        ]
    }

    private static let logger = TrailLogger(.mcp, "capture")

    /// The image to show alongside the result; without it the result still carries its path.
    private static func readFile(_ url: URL) -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch {
            logger.debug("Capture image not attached", ["path": .private(url.path), "error.type": .type(of: error), "error": .private(error)])
            return nil
        }
    }

    /// " Sound: recorded (aac, 12.3 s)." for a video; nothing for an image.
    private static func soundText(_ capture: Capture) -> String {
        guard let sound = capture.video?.sound else { return "" }
        return " Sound: \(sound.summary)."
    }

    /// A video that ended early says so first: it is not the whole recording.
    private static func stopText(_ capture: Capture) -> String {
        capture.phase == .interrupted
            ? "\(capture.captureID) ended before it was stopped; what it recorded is at \(capture.path)."
            : "Stopped \(capture.captureID) at \(capture.path)."
    }

    private static func interruptionText(_ capture: Capture) -> String {
        guard let interruptions = capture.video?.interruptions, !interruptions.isEmpty else { return "" }
        return " Interrupted: \(interruptions.map(\.summary).joined(separator: "; "))."
    }

    /// Exactly one of `captureId` and `path`.
    private static func reference(_ arguments: Arguments) throws -> CaptureReference {
        switch (arguments.captureID, arguments.path) {
        case let (captureID?, nil): .id(captureID)
        case let (nil, path?): .path(path)
        default: throw TrailMCPArgumentError(message: "Give exactly one of captureId and path.")
        }
    }

    private static func required(_ captureID: String?) throws -> String {
        guard let captureID, !captureID.isEmpty else {
            throw TrailMCPArgumentError(message: "Missing required argument: captureId.")
        }
        return captureID
    }

    /// Dates are ISO 8601 strings, as in the CLI.
    private static func encoded(_ output: Output) throws -> Value {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try JSONDecoder().decode(Value.self, from: encoder.encode(output))
    }

    /// Each Capture named in the answer also comes as a `resource_link` (`trail://captures/{id}`)
    /// the agent can cite or reread; a list stays links-free to keep it small.
    private static func respond(text: String, output: Output) throws -> CallTool.Result {
        let links = output.captures.count == 1 ? output.captures.map(TrailMCPStateResources.link(to:)) : []
        return try TrailMCPResult.success(text: text, output: try encoded(output), additionalContent: links)
    }

    private enum Action: String, Decodable, Sendable {
        case image
        case videoStart = "start_video"
        case videoStop = "stop_video"
        case list
        case show
        case `import`
        case export
        case delete
    }

    private struct Arguments: Decodable, Sendable {
        let action: Action
        let deviceID: String?
        let applicationID: String?
        let deviceSound: Bool?
        let captureID: String?
        let captureIDs: [String]?
        let path: String?
        let kind: CaptureKind?
        let framed: Bool?
        let background: String?
        let aspect: CaptureAspect?
        let touches: Bool?
        let touchColor: String?
        let codec: CaptureCodec?
        let captions: Bool?
        let mode: CaptureExportMode?
        let confirmedPauses: [CaptureTimeRange]?
        let restored: [CaptureTimeRange]?
        let failures: [Int]?
        let minimumPauseMilliseconds: Int?
        let contextMilliseconds: Int?
        let beforeFailureMilliseconds: Int?
        let compact: Bool?
        let sensitivity: CapturePauseSensitivity?

        private enum CodingKeys: String, CodingKey {
            case action, path, kind, framed, background, aspect, touches, touchColor, codec, captions, deviceSound
            case mode, confirmedPauses, restored, failures, minimumPauseMilliseconds, contextMilliseconds
            case beforeFailureMilliseconds, compact, sensitivity
            case deviceID = "deviceId"
            case applicationID = "applicationId"
            case captureID = "captureId"
            case captureIDs = "captureIds"
        }
    }

    private struct Output: Codable, Sendable {
        let captures: [Capture]
        var export: CaptureExport?
        var deleted: [String]?
        var imported: Bool?
        var notes: [String]?
        let metadata: ResponseMetadata

        init(
            captures: [Capture],
            export: CaptureExport? = nil,
            deleted: [String]? = nil,
            imported: Bool? = nil,
            notes: [String]? = nil,
            metadata: ResponseMetadata
        ) {
            self.notes = notes
            self.captures = captures
            self.export = export
            self.deleted = deleted
            self.imported = imported
            self.metadata = metadata
        }
    }

    private static var inputSchema: Value {
        let instant = TrailMCPSchema.integer(minimum: 0, maximum: 2_147_483_647)
        let duration = TrailMCPSchema.integer(minimum: 1, maximum: 2_147_483_647)
        let interval = TrailMCPSchema.object(
            properties: ["startMilliseconds": instant, "endMilliseconds": duration],
            required: ["startMilliseconds", "endMilliseconds"]
        )
        return TrailMCPSchema.rootObject(
            properties: TrailMCPToolSupport.inputProperties([
                "action": TrailMCPSchema.string(enum: ["image", "start_video", "stop_video", "list", "show", "import", "export", "delete"]),
                "applicationId": TrailMCPSchema.string(description: "image, start_video: the app the Capture is of, when you know it (else the focused one)."),
                "deviceSound": TrailMCPSchema.boolean(description: "start_video: record the device's sound for this video (true) or not (false); absent follows set_capture_settings."),
                "captureId": TrailMCPSchema.string(description: "The Capture to stop, show, export or delete."),
                "path": TrailMCPSchema.string(description: "show, export, import: an absolute path to a .trailcapture package."),
                "captureIds": TrailMCPSchema.array(items: TrailMCPSchema.string(), maximumItems: 1000),
                "kind": TrailMCPSchema.string(description: "list: only images or only videos.", enum: ["image", "video"]),
                "framed": TrailMCPSchema.boolean(),
                "background": TrailMCPSchema.string(description: "#RRGGBB, or none (images only)."),
                "aspect": TrailMCPSchema.string(enum: ["square", "portrait", "fourByFive", "landscape"]),
                "touches": TrailMCPSchema.boolean(),
                "touchColor": TrailMCPSchema.string(description: "#RRGGBB."),
                "codec": TrailMCPSchema.string(enum: ["hevc", "h264"]),
                "captions": TrailMCPSchema.boolean(),
                "mode": TrailMCPSchema.string(enum: CaptureExportMode.allCases.map(\.rawValue)),
                "confirmedPauses": TrailMCPSchema.array(
                    items: interval, maximumItems: 1024,
                    description: "A nonempty list of confirmed human or agent pauses replaces automatic selection. Trail rechecks the timeline and frames. Exclude hangs, loading, errors and gaps."
                ),
                "restored": TrailMCPSchema.array(items: interval, maximumItems: 1024, description: "Keep at original speed."),
                "failures": TrailMCPSchema.array(items: instant, maximumItems: 1024, description: "Failure times in ms."),
                "minimumPauseMilliseconds": duration,
                "contextMilliseconds": duration,
                "beforeFailureMilliseconds": duration,
                "compact": TrailMCPSchema.boolean(),
                "sensitivity": TrailMCPSchema.string(
                    description: "Balanced (default) allows slight compression noise. Strict requires identical pixels.",
                    enum: CapturePauseSensitivity.allCases.map(\.rawValue)
                ),
            ]),
            required: ["action"]
        )
    }

    private static let outputSchemas: (gallery: Value, transfer: Value) = {
        let view = TrailMCPSchema.object(
            properties: [
                "ageMilliseconds": TrailMCPSchema.integer(minimum: 0),
                "hingeAngleDegrees": TrailMCPSchema.number(minimum: 0, maximum: 180),
                "rotation": TrailMCPSchema.array(items: TrailMCPSchema.number()),
                "foldTurnShare": TrailMCPSchema.number(minimum: 0, maximum: 1),
            ],
            required: ["hingeAngleDegrees", "rotation", "foldTurnShare"]
        )
        let image = TrailMCPSchema.object(
            properties: [
                "file": TrailMCPSchema.string(),
                "width": TrailMCPSchema.integer(minimum: 1),
                "height": TrailMCPSchema.integer(minimum: 1),
                "geometry": TrailMCPCommonSchemas.screenGeometry,
                "hingeAngleDegrees": TrailMCPSchema.number(),
                "view": view,
            ],
            required: ["file", "width", "height", "geometry"]
        )
        let segment = TrailMCPSchema.object(
            properties: [
                "panel": TrailMCPSchema.string(),
                "file": TrailMCPSchema.string(),
                "width": TrailMCPSchema.integer(minimum: 1),
                "height": TrailMCPSchema.integer(minimum: 1),
                "codec": TrailMCPSchema.string(),
                "startMilliseconds": TrailMCPSchema.integer(minimum: 0),
                "frames": TrailMCPSchema.integer(minimum: 0),
                "skippedFrames": TrailMCPSchema.integer(minimum: 0),
                "byteCount": TrailMCPSchema.integer(minimum: 0),
            ],
            required: ["panel", "file", "width", "height", "codec", "startMilliseconds", "frames", "skippedFrames", "byteCount"]
        )
        let soundTrack = TrailMCPSchema.object(
            properties: [
                "file": TrailMCPSchema.string(),
                "startMilliseconds": TrailMCPSchema.integer(minimum: 0),
                "codec": TrailMCPSchema.string(),
                "sampleRate": TrailMCPSchema.integer(minimum: 1),
                "channels": TrailMCPSchema.integer(minimum: 1),
                "byteCount": TrailMCPSchema.integer(minimum: 0),
                "durationMilliseconds": TrailMCPSchema.integer(minimum: 0),
                "gaps": TrailMCPSchema.array(items: TrailMCPSchema.object(
                    properties: [
                        "startMilliseconds": TrailMCPSchema.integer(minimum: 0),
                        "durationMilliseconds": TrailMCPSchema.integer(minimum: 1),
                    ],
                    required: ["startMilliseconds", "durationMilliseconds"]
                )),
                "gapsTruncated": TrailMCPSchema.boolean(),
            ],
            required: ["file", "startMilliseconds", "codec", "sampleRate", "channels", "byteCount", "durationMilliseconds"]
        )
        let sound = TrailMCPSchema.object(
            properties: [
                "state": TrailMCPSchema.string(enum: ["recorded", "off", "unavailable"]),
                "track": soundTrack,
                "reason": TrailMCPSchema.string(
                    enum: ["ios_26_or_earlier", "permission_denied", "sound_setting_off", "android_12_or_earlier", "capture_failed"]
                ),
            ],
            required: ["state"]
        )
        let caption = TrailMCPSchema.object(
            properties: [
                "text": TrailMCPSchema.string(),
                "startMilliseconds": TrailMCPSchema.integer(minimum: 0),
                "endMilliseconds": TrailMCPSchema.integer(minimum: 0),
                "wholeEndMilliseconds": TrailMCPSchema.integer(minimum: 0),
            ],
            required: ["text", "startMilliseconds", "endMilliseconds"]
        )
        let video = TrailMCPSchema.object(
            properties: [
                "endedAt": TrailMCPSchema.string(),
                "durationMilliseconds": TrailMCPSchema.integer(minimum: 0),
                "timeline": TrailMCPSchema.string(),
                "segments": TrailMCPSchema.array(items: segment),
                "sound": sound,
                "captions": TrailMCPSchema.array(items: caption),
                "rotateByHeldOrientation": TrailMCPSchema.boolean(),
                "idleSections": TrailMCPSchema.array(items: TrailMCPSchema.object(
                    properties: [
                        "startMilliseconds": TrailMCPSchema.integer(minimum: 0),
                        "endMilliseconds": TrailMCPSchema.integer(minimum: 1),
                    ],
                    required: ["startMilliseconds", "endMilliseconds"]
                )),
                "interruptions": TrailMCPSchema.array(items: TrailMCPSchema.object(
                    properties: [
                        "startMilliseconds": TrailMCPSchema.integer(minimum: 0),
                        "durationMilliseconds": TrailMCPSchema.integer(minimum: 0),
                        "code": TrailMCPSchema.string(),
                    ],
                    required: ["startMilliseconds", "code"]
                )),
            ],
            required: ["timeline", "segments", "sound"]
        )
        let rect = TrailMCPSchema.object(
            properties: [
                "x": TrailMCPSchema.number(),
                "y": TrailMCPSchema.number(),
                "width": TrailMCPSchema.number(minimum: 0),
                "height": TrailMCPSchema.number(minimum: 0),
            ],
            required: ["x", "y", "width", "height"]
        )
        let frame = TrailMCPSchema.object(
            properties: [
                "size": TrailMCPSchema.object(
                    properties: [
                        "width": TrailMCPSchema.integer(minimum: 1),
                        "height": TrailMCPSchema.integer(minimum: 1),
                    ],
                    required: ["width", "height"]
                ),
                "screenRect": rect,
                "cornerRadii": TrailMCPSchema.array(items: TrailMCPSchema.number(minimum: 0)),
                "contentRotation": TrailMCPSchema.integer(minimum: 0),
                "layers": TrailMCPSchema.array(items: TrailMCPSchema.object(
                    properties: [
                        "role": TrailMCPSchema.string(),
                        "maskPolarity": TrailMCPSchema.string(),
                        "file": TrailMCPSchema.string(),
                        "source": rect,
                        "destination": rect,
                    ],
                    required: ["role", "file", "source", "destination"]
                )),
            ],
            required: ["size", "screenRect", "cornerRadii", "contentRotation", "layers"]
        )
        let time = TrailMCPSchema.integer(minimum: 0)
        let clocks = ["sourceStartMilliseconds", "sourceEndMilliseconds", "outputStartMilliseconds", "outputEndMilliseconds"]
        var fields = Dictionary(uniqueKeysWithValues: clocks.map { ($0, time) })
        let edit = TrailMCPSchema.object(properties: fields, required: clocks)
        fields["runId"] = .object(["type": "string", "minLength": 1])
        fields["index"] = TrailMCPSchema.integer(minimum: 0)
        fields["tool"] = TrailMCPSchema.string()
        fields["outcome"] = TrailMCPSchema.string(enum: CaptureScenarioOutcome.allCases.map(\.rawValue))
        fields["partial"] = TrailMCPSchema.boolean()
        fields["effectUncertain"] = TrailMCPSchema.boolean()
        let step = TrailMCPSchema.object(
            properties: fields,
            required: clocks + ["runId", "outcome", "partial", "effectUncertain"]
        )
        let export = TrailMCPSchema.object(
            properties: [
                "captureId": TrailMCPSchema.string(),
                "exportId": TrailMCPSchema.string(),
                "kind": TrailMCPSchema.string(enum: ["image", "video"]),
                "path": TrailMCPSchema.string(),
                "width": TrailMCPSchema.integer(minimum: 1),
                "height": TrailMCPSchema.integer(minimum: 1),
                "byteCount": TrailMCPSchema.integer(minimum: 0),
                "codec": TrailMCPSchema.string(enum: ["hevc", "h264"]),
                "durationMilliseconds": TrailMCPSchema.integer(minimum: 0),
                "frames": TrailMCPSchema.integer(minimum: 0),
                "captions": TrailMCPSchema.boolean(),
                "edits": TrailMCPSchema.array(items: edit),
                "scenarioSteps": TrailMCPSchema.array(items: step),
                "sourceByteCount": TrailMCPSchema.integer(minimum: 0),
                "allocatedByteCount": TrailMCPSchema.integer(minimum: 0),
                "sourceDurationMilliseconds": TrailMCPSchema.integer(minimum: 0),
            ],
            required: ["captureId", "kind", "path", "width", "height", "byteCount"]
        )
        let receipt = TrailMCPSchema.object(
            properties: [
                "exportId": TrailMCPSchema.string(),
                "phase": TrailMCPSchema.string(enum: ["rendering", "completed", "failed", "interrupted", "unavailable"]),
                "startedAt": TrailMCPSchema.string(),
                "progress": TrailMCPSchema.integer(minimum: 0, maximum: 100),
                "result": export,
            ],
            required: ["exportId", "phase", "startedAt"]
        )
        let capture = TrailMCPSchema.object(
            properties: [
                "captureId": TrailMCPSchema.string(),
                "kind": TrailMCPSchema.string(enum: ["image", "video"]),
                "name": TrailMCPSchema.string(),
                "title": TrailMCPSchema.string(),
                "formatVersion": TrailMCPSchema.integer(minimum: 1),
                "writerVersion": TrailMCPSchema.string(),
                "deviceId": TrailMCPSchema.string(),
                "deviceName": TrailMCPSchema.string(),
                "deviceOs": TrailMCPSchema.string(),
                "applicationId": TrailMCPSchema.string(),
                "applicationName": TrailMCPSchema.string(),
                "applicationVersion": TrailMCPSchema.string(),
                "phase": TrailMCPSchema.string(enum: ["recording", "ready", "interrupted"]),
                "createdAt": TrailMCPSchema.string(),
                "path": TrailMCPSchema.string(),
                "foldable": TrailMCPSchema.boolean(),
                "hardwareModel": TrailMCPSchema.string(),
                "preview": TrailMCPSchema.string(),
                "thumbnail": TrailMCPSchema.string(),
                "previewLook": TrailMCPSchema.string(),
                "frame": frame,
                "image": image,
                "video": video,
                "exports": TrailMCPSchema.array(items: receipt),
            ],
            required: ["captureId", "kind", "name", "formatVersion", "phase", "createdAt", "path", "foldable"]
        )
        var properties = [
            "captures": TrailMCPSchema.array(items: capture),
            "deleted": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "imported": TrailMCPSchema.boolean(),
            "notes": TrailMCPSchema.array(items: TrailMCPSchema.string()),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ]
        let required = ["captures", "metadata"]
        let gallery = TrailMCPSchema.rootObject(properties: properties, required: required)
        properties["export"] = export
        return (gallery, TrailMCPSchema.rootObject(properties: properties, required: required))
    }()
}
