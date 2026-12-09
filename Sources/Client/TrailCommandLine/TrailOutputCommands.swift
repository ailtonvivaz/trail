import ArgumentParser
import Foundation
import TrailClient

struct ScreenCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "screen",
        abstract: "Look at the screen: its geometry, or an image of it. Nothing is saved; `trail capture image` keeps one in the gallery.",
        subcommands: [
            ScreenInfoCommand.self,
            ScreenImageCommand.self,
            ScreenProtectedCommand.self,
        ],
        defaultSubcommand: ScreenInfoCommand.self
    )
}

struct ScreenInfoCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "info",
        abstract: "Read the current screen geometry and orientation."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false


    mutating func run() async throws {
        try await runCommand(command: "screen", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Reading screen…"
            ) {
                try await environment.screenInfo(selected.deviceID)
            }
            try output.result(
                command: "screen",
                json: json,
                brief: ScreenInfoBrief(result),
                human: screenBriefDescription(ScreenInfoBrief(result))
            )
        }
    }
}

struct ScreenProtectedCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "protected",
        abstract: "Say whether the screen is one the device keeps out of capture (black in screenshots and the stream)."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "screen.protected", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Reading screen…"
            ) {
                try await environment.protectedScreen(selected.deviceID)
            }
            try output.success(
                command: "screen.protected",
                payload: result,
                json: json,
                human: protectedScreenDescription(
                    result.protectedScreen,
                    captureShows: result.captureShowsProtectedScreens
                )
            )
        }
    }
}

/// One terse line for people; agents read the same through MCP with guidance.
/// `captureShows`: this device's capture shows protected screens anyway (Android Emulator), so the
/// screen is still reported (it asks for the credential) but the image is not black.
func protectedScreenDescription(_ screen: ProtectedScreen?, captureShows: Bool = false) -> String {
    guard let screen else {
        return "Not protected: screenshots and the stream show the screen."
    }
    if screen.isSwipeLock {
        return "Keyguard up, device NOT locked: swipe up to continue (no credential asked). Not protected: "
            + "screenshots and the stream show it. Trail never unlocks the device by itself."
    }
    let what: String = switch screen.kind {
    case .lockScreen:
        switch screen.credential {
        case .pin: "Lock screen PIN entry"
        case .password: "Lock screen password entry"
        case .pattern: "Lock screen pattern entry"
        case .swipe, nil: "Lock screen credential entry"
        }
    case .credentialConfirmation:
        switch screen.credential {
        case .pin: "Android asking for the device PIN"
        case .password: "Android asking for the device password"
        case .pattern: "Android asking for the device pattern"
        case .swipe, nil: "Android asking for the device credential"
        }
    case .biometricPrompt:
        screen.packageName.map { "Fingerprint prompt for \($0)" } ?? "Fingerprint prompt"
    case .application:
        screen.packageName.map { "Secure screen of \($0)" } ?? "Secure app screen"
    }
    let keyboard = screen.keyboardShown
        ? " The on-screen keyboard is up (hidden too): the first Back only closes it."
        : ""
    if captureShows {
        return "Protected: \(what). This device's screenshots and stream show it anyway; input reaches it."
    }
    return "Protected: \(what). Screenshots and the stream show it black; input still reaches it.\(keyboard)"
}

struct ScreenImageCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "image",
        abstract: "Write the screen as it is now to an image file, to look at (longest side 1024 px; --resolution native: full size PNG); nothing goes to the gallery."
    )

    @Argument(help: "Destination path: .png or .jpg/.jpeg gives that format (native needs .png).")
    var outputPath: String

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Replace an existing destination file.")
    var force = false

    @Option(
        name: .long,
        help: "Show the screen as a vision difference sees it: blurred, protan, deutan, tritan, or grayscale."
    )
    var vision: String?

    @Option(name: .long, help: "With --vision: color severity or blur intensity, 0 through 10.")
    var level: Int?

    @Option(
        name: .long,
        help: "default: longest side 1024 px (JPEG q0.75 for .jpg). native: the captured PNG, full size, .png path only."
    )
    var resolution: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let simulation = try visionSimulation(vision, level: level)
        let imageResolution = try screenImageResolution(resolution)
        try await runCommand(command: "screen.image", json: json) { environment, output in
            let destination = try absoluteOutputURL(
                outputPath,
                relativeTo: environment.currentDirectory
            )
            let format = try screenImageFormat(forPath: destination)

            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let capture = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Reading the screen…"
            ) {
                try await environment.captureScreenImage(selected.deviceID)
            }
            let image = try capture.deliveredImage(
                simulating: simulation,
                resolution: imageResolution,
                format: format
            )
            try environment.writeFile(image.data, destination, force)

            let result = ScreenImageCommandResult(
                deviceID: capture.deviceID,
                outputPath: destination.path,
                byteCount: image.data.count,
                vision: simulation?.mode,
                sha256: capture.sha256,
                geometry: capture.geometry,
                sessionID: capture.sessionID,
                generation: capture.generation,
                capturedAtMonotonicNanoseconds: capture.capturedAtMonotonicNanoseconds,
                metadata: capture.metadata
            )
            try output.success(
                command: "screen.image",
                payload: result,
                json: json,
                human: "Screen image written to \(destination.path)\n"
                    + (simulation.map { "Vision: \($0.mode.rawValue)\n" } ?? "")
                    + "Size: \(image.data.count) bytes\n"
                    + "SHA-256 of the captured frame: \(capture.sha256)"
            )
        }
    }
}

struct SnapshotCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "snapshot",
        abstract: "Read the screen of an app: one line per element; --json gives the full canonical snapshot."
    )

    @Option(name: .long, help: "Bundle identifier of the foreground application.")
    var app: String

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit the full canonical snapshot as one stable JSON result envelope.")
    var json = false

    @Option(
        name: .long,
        parsing: .upToNextOption,
        help: "Rarely needed: keyboard (its keys as lines) and offscreen (elements past the screen as lines with their side). Comma or space separated."
    )
    var include: [String] = []

    mutating func run() async throws {
        try await runCommand(command: "snapshot", json: json) { environment, output in
            // --json is the canonical tree, every element: layers shape the agent view only.
            if json, !include.isEmpty {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "--include shapes the agent view; --json already has every element."
                )
            }
            let layers = try perceptionLayers(include)
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Reading interface…"
            ) {
                // Text is the compact agent view (J7), the same lines the MCP gives; JSON stays the
                // full canonical tree.
                json
                    ? try await environment.capturePerceptionSnapshot(selected.deviceID, app)
                    : try await environment.captureAgentPerceptionSnapshot(selected.deviceID, app, layers)
            }
            try output.success(
                command: "snapshot",
                payload: result,
                json: json,
                human: PerceptionCompactRenderer.text(result)
            )
        }
    }
}

/// `--include keyboard,offscreen` or `--include keyboard offscreen`.
func perceptionLayers(_ values: [String]) throws -> Set<PerceptionLayer> {
    var layers: Set<PerceptionLayer> = []
    for value in values.flatMap({ $0.split(separator: ",") }) {
        let name = value.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { continue }
        guard let layer = PerceptionLayer(rawValue: name) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Unknown layer \"\(name)\": use keyboard or offscreen."
            )
        }
        layers.insert(layer)
    }
    return layers
}

/// `--vision` and `--level` as a simulation; nil when no vision difference is asked.
/// The file's format follows its extension; the path is never renamed.
func screenImageFormat(forPath url: URL) throws -> ScreenImageFormat {
    switch url.pathExtension.lowercased() {
    case "png": return .png
    case "jpg", "jpeg": return .jpeg
    default:
        throw TrailClientError(
            code: .invalidArgument,
            message: "The destination needs a .png or .jpg extension: it sets the image format."
        )
    }
}

func screenImageResolution(_ value: String?) throws -> ScreenImageResolution {
    guard let value else { return .default }
    guard let resolution = ScreenImageResolution(rawValue: value) else {
        throw ValidationError("--resolution must be default or native.")
    }
    return resolution
}

func visionSimulation(_ vision: String?, level: Int?) throws -> VisualAccessibilitySimulation? {
    guard let vision else {
        guard level == nil else { throw ValidationError("--level needs --vision.") }
        return nil
    }
    guard let mode = VisualAccessibilityMode(rawValue: vision) else {
        throw ValidationError("--vision must be normal, blurred, protan, deutan, tritan, or grayscale.")
    }
    let parsedLevel = try level.map { value in
        guard let parsed = VisualAccessibilityLevel(rawValue: value) else {
            throw ValidationError("--level must be 0 through 10.")
        }
        return parsed
    }
    return VisualAccessibilitySimulation(mode: mode, level: parsedLevel)
}

private struct ScreenImageCommandResult: Encodable {
    let deviceID: String
    let outputPath: String
    let byteCount: Int
    let vision: VisualAccessibilityMode?
    let sha256: String
    let geometry: ScreenGeometry
    let sessionID: String
    let generation: UInt64
    let capturedAtMonotonicNanoseconds: UInt64
    let metadata: ResponseMetadata

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case outputPath
        case byteCount
        case vision
        case sha256
        case geometry
        case sessionID = "sessionId"
        case generation
        case capturedAtMonotonicNanoseconds
        case metadata
    }
}

struct SelectedDevice {
    let deviceID: String
}

enum TrailCLIHelp {
    /// Every `--device` accepts the same selectors: the daemon resolves them, and each result
    /// carries the canonical device ID.
    static var device: ArgumentHelp {
        "Device ID, short reference, exact name, or unique platform. Overrides TRAIL_DEVICE."
    }
}

func selectDevice(
    explicitDeviceID: String?,
    environment: TrailCommandEnvironment,
    output: TrailCommandOutput
) async throws -> SelectedDevice {
    if let explicitDeviceID {
        guard !explicitDeviceID.isEmpty else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "--device must not be empty."
            )
        }
        return SelectedDevice(deviceID: explicitDeviceID)
    }
    if let environmentDevice = environment.variables["TRAIL_DEVICE"] {
        guard !environmentDevice.isEmpty else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "TRAIL_DEVICE must not be empty."
            )
        }
        return SelectedDevice(deviceID: environmentDevice)
    }
    return SelectedDevice(deviceID: "@started")
}

func absoluteOutputURL(_ path: String, relativeTo currentDirectory: URL) throws -> URL {
    guard !path.isEmpty else {
        throw TrailClientError(
            code: .invalidArgument,
            message: "The screenshot output path must not be empty.",
            details: [.init(key: "field", value: "outputPath")]
        )
    }
    let candidate = URL(fileURLWithPath: path, relativeTo: currentDirectory)
        .absoluteURL
        .standardizedFileURL
    guard !candidate.hasDirectoryPath else {
        throw TrailClientError(
            code: .invalidArgument,
            message: "The screenshot output path must identify a file.",
            details: [.init(key: "outputPath", value: candidate.path)]
        )
    }
    return candidate
}

/// `Viewport: 402 × 874 pt`, `Scale: 3×`, `Orientation: portrait`: the geometry an agent needs
/// to read points, without pixels, display, radii and the Session.
func screenBriefDescription(_ brief: ScreenInfoBrief) -> String {
    [
        "Viewport: \(number(brief.viewport[0])) × \(number(brief.viewport[1])) pt",
        "Scale: \(number(brief.scale))×",
        "Orientation: \(brief.orientation.rawValue)",
    ].joined(separator: "\n")
}


private func number(_ value: Double) -> String {
    let rendered = String(value)
    return rendered.hasSuffix(".0") ? String(rendered.dropLast(2)) : rendered
}
