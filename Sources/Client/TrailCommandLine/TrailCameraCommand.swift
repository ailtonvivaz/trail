import ArgumentParser
import TrailClient

struct CameraCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "camera",
        abstract: "Inspect and control the Camera source for one device.",
        subcommands: [
            CameraPreviewCommand.self,
            CameraCodesCommand.self,
            CameraDescribeCommand.self,
            CameraSetCommand.self,
            CameraConfirmCommand.self,
            CameraClearCommand.self,
            CameraHealthCommand.self,
            CameraRestartCommand.self,
            CameraReleaseCommand.self,
            CameraHostCamerasCommand.self,
        ],
    )
}

struct CameraPreviewCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "preview",
        abstract: "Write the current injected Camera frame to a PNG or JPEG file.",
    )

    @Argument(help: "Destination image path.")
    var outputPath: String

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Maximum output width without upscaling.")
    var maxWidth: Int?

    @Option(name: .long, help: "Image format: png or jpeg.")
    var format = "png"

    @Flag(name: .long, help: "Replace an existing destination file.")
    var force = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let outputPath = outputPath
        let maxWidth = maxWidth
        let format = try cameraPreviewFormat(format)
        let force = force
        let json = json
        try await runCameraCommand(command: "camera.preview", device: device, json: json) {
            environment, output, deviceID in
            let destination = try absoluteOutputURL(
                outputPath,
                relativeTo: environment.currentDirectory,
            )
            let result = try await environment.captureCameraPreview(deviceID, maxWidth, format)
            guard let frame = result.frame else {
                throw TrailClientError(
                    code: .targetNotFound,
                    message: "No injected Camera frame is available.",
                )
            }
            try environment.writeFile(frame.data, destination, force)
            let payload = CameraPreviewCommandResult(
                deviceID: result.deviceID,
                outputPath: destination.path,
                byteCount: frame.data.count,
                format: frame.format,
                width: frame.width,
                height: frame.height,
                origin: frame.origin,
                safeArea: frame.safeArea,
                sessionID: result.sessionID,
                generation: result.generation,
                metadata: result.metadata,
            )
            try output.success(
                command: "camera.preview",
                payload: payload,
                json: json,
                human: "Camera preview written to \(destination.path)\n"
                    + "Size: \(frame.width) × \(frame.height), \(frame.data.count) bytes",
            )
        }
    }
}

struct CameraCodesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "codes",
        abstract: "Read QR codes from the current injected Camera frame.",
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        try await runCameraCommand(command: "camera.codes", device: device, json: json) {
            environment, output, deviceID in
            let result = try await environment.readCameraCodes(deviceID)
            try output.success(
                command: "camera.codes",
                payload: result,
                json: json,
                human: cameraCodesDescription(result),
            )
        }
    }
}

private struct CameraPreviewCommandResult: Encodable {
    let deviceID: String
    let outputPath: String
    let byteCount: Int
    let format: CameraPreviewFormat
    let width: Int
    let height: Int
    let origin: CameraPreviewOrigin
    let safeArea: CameraFrameRect
    let sessionID: String
    let generation: UInt64
    let metadata: ResponseMetadata

    private enum CodingKeys: String, CodingKey {
        case outputPath, byteCount, format, width, height, origin, safeArea, generation, metadata
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

struct CameraDescribeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "describe",
        abstract: "Describe Camera sources, coverage, activation and runtime state.",
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        try await runCameraCommand(command: "camera.describe", device: device, json: json) {
            environment, output, deviceID in
            let result = try await environment.describeCamera(deviceID)
            try output.success(
                command: "camera.describe",
                payload: result,
                json: json,
                human: cameraDescription(result),
            )
        }
    }
}

struct CameraSetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Set an image, video or host webcam as the Camera source.",
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Source kind: image, video or webcam.")
    var kind: String

    @Option(name: .long, help: "Absolute image or video path.")
    var path: String?

    @Option(name: .long, help: "Stable host webcam identifier.")
    var webcam: String?

    @Option(name: .long, help: "Application bundle identifier allowed to load Camera hooks.")
    var app: String

    @Option(name: .long, help: "Composition mode: contain or cover.")
    var fit = "contain"

    @Flag(
        inversion: .prefixedNo,
        help: "Flip the picture horizontally, like a selfie camera. Default: on for a webcam, off for an image or video."
    )
    var mirror: Bool?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let sourceKind = kind
        let sourcePath = path
        let webcamID = webcam
        let applicationID = app
        let sourceFit = fit
        let sourceMirror = mirror
        let json = json
        try await runCameraCommand(command: "camera.set", device: device, json: json) {
            environment, output, deviceID in
            let source = try CameraSource(
                kind: cameraSourceKind(sourceKind),
                path: sourcePath,
                webcamID: webcamID,
                fit: cameraSourceFit(sourceFit),
                mirror: sourceMirror,
            )
            let result = try await environment.setCameraSource(
                deviceID,
                CameraSourceSelection(source: source, applicationID: applicationID),
            )
            try output.success(
                command: "camera.set",
                payload: result,
                json: json,
                human: cameraMutationDescription("Camera source set", result: result),
            )
        }
    }
}

struct CameraConfirmCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "confirm",
        abstract: "Confirm pending Camera activation against the current app process.",
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        try await runCameraCommand(command: "camera.confirm", device: device, json: json) {
            environment, output, deviceID in
            let result = try await environment.confirmCameraActive(deviceID)
            try output.success(
                command: "camera.confirm",
                payload: result,
                json: json,
                human: result.confirmed
                    ? "Camera activation confirmed for \(result.deviceID)."
                    : "Camera activation remains pending for \(result.deviceID).",
            )
        }
    }
}

struct CameraClearCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clear",
        abstract: "Clear Camera source and ownership without disturbing Network hooks.",
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        try await runCameraCommand(command: "camera.clear", device: device, json: json) {
            environment, output, deviceID in
            let result = try await environment.clearCamera(deviceID)
            try output.success(
                command: "camera.clear",
                payload: result,
                json: json,
                human: cameraMutationDescription("Camera source cleared", result: result),
            )
        }
    }
}

/// The Mac's cameras a device can use as its camera source (`camera set --kind webcam`).
struct CameraHostCamerasCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "host-cameras",
        abstract: "List the Mac cameras a device can use as its webcam source.",
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        try await runCameraCommand(command: "camera.host-cameras", device: device, json: json) {
            environment, output, deviceID in
            let result = try await environment.hostCameras(deviceID)
            let catalog = result.catalog
            let lines = catalog.devices.map { camera in
                var line = "\(camera.id)\t\(camera.kind.rawValue)\t\(camera.name)"
                if !camera.supported { line += " (unsupported)" }
                if camera.selected == true { line += " (selected)" }
                if camera.isDefault == true { line += " (default)" }
                return line
            }
            let human = (["Camera access: \(catalog.authorization.rawValue)"]
                + (lines.isEmpty ? ["No Mac cameras found."] : lines)).joined(separator: "\n")
            try output.success(
                command: "camera.host-cameras",
                payload: result,
                json: json,
                human: human,
            )
        }
    }
}

struct CameraHealthCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "health",
        abstract: "Check Camera producer and hook health.",
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        try await runCameraCommand(command: "camera.health", device: device, json: json) {
            environment, output, deviceID in
            let result = try await environment.cameraRuntimeHealth(deviceID)
            let capture = result.runtime.captureState.map { ", capture=\($0.rawValue)" } ?? ""
            let reason = result.runtime.diagnostic.map { " Reason: \($0.message)." } ?? ""
            try output.success(
                command: "camera.health",
                payload: result,
                json: json,
                human: "Camera runtime is \(result.healthy ? "healthy" : "unhealthy") "
                    + "for \(result.deviceID) (\(result.runtime.state.rawValue)\(capture)).\(reason)",
            )
        }
    }
}

struct CameraRestartCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restart",
        abstract: "Restart the Camera producer while preserving source and hooks.",
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        try await runCameraCommand(command: "camera.restart", device: device, json: json) {
            environment, output, deviceID in
            let result = try await environment.restartCameraRuntime(deviceID)
            try output.success(
                command: "camera.restart",
                payload: result,
                json: json,
                human: cameraMutationDescription("Camera runtime restarted", result: result),
            )
        }
    }
}

struct CameraReleaseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "release",
        abstract: "Release Camera producer resources while preserving desired source state.",
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let json = json
        try await runCameraCommand(command: "camera.release", device: device, json: json) {
            environment, output, deviceID in
            let result = try await environment.releaseCameraRuntime(deviceID)
            try output.success(
                command: "camera.release",
                payload: result,
                json: json,
                human: cameraMutationDescription("Camera runtime released", result: result),
            )
        }
    }
}

private func runCameraCommand(
    command: String,
    device: String?,
    json: Bool,
    operation: @escaping @Sendable (
        TrailCommandEnvironment,
        TrailCommandOutput,
        String
    ) async throws -> Void,
) async throws {
    try await runCommand(command: command, json: json) { environment, output in
        let selected = try await selectDevice(
            explicitDeviceID: device,
            environment: environment,
            output: output,
        )
        try await operation(environment, output, selected.deviceID)
    }
}

private func cameraSourceKind(_ rawValue: String) throws -> CameraSourceKind {
    guard let value = CameraSourceKind(rawValue: rawValue) else {
        throw cameraArgumentError(field: "kind", value: rawValue)
    }
    return value
}

private func cameraSourceFit(_ rawValue: String) throws -> CameraSourceFit {
    guard let value = CameraSourceFit(rawValue: rawValue) else {
        throw cameraArgumentError(field: "fit", value: rawValue)
    }
    return value
}

private func cameraPreviewFormat(_ rawValue: String) throws -> CameraPreviewFormat {
    guard let value = CameraPreviewFormat(rawValue: rawValue) else {
        throw cameraArgumentError(field: "format", value: rawValue)
    }
    return value
}

private func cameraCodesDescription(_ result: CameraCodesResult) -> String {
    guard let codes = result.codes else {
        return "No Camera frame is currently available for \(result.deviceID)."
    }
    guard !codes.isEmpty else {
        return "No QR codes detected for \(result.deviceID)."
    }
    let lines = codes.enumerated().map { index, code in
        "\(index + 1). \(code.symbology.rawValue): \(String(reflecting: code.payload))"
    }
    return (["Camera codes for \(result.deviceID):"] + lines).joined(separator: "\n")
}

private func cameraArgumentError(field: String, value: String) -> TrailClientError {
    TrailClientError(
        code: .invalidArgument,
        message: "Invalid Camera \(field): \(value).",
        details: [.init(key: "field", value: field)],
    )
}

private func cameraDescription(_ result: CameraDescriptionResult) -> String {
    let source = result.description.runtime.activeSource?.kind.rawValue
        ?? result.description.runtime.pendingSource?.kind.rawValue
        ?? "none"
    let surfaces = result.description.surfaces.map {
        let state = $0.supported ? "supported" : "unsupported"
        return "\($0.id)=\(state)"
    }.joined(separator: ", ")
    let frame = result.description.frame.map {
        let safeArea = $0.safeArea.map {
            " safe-area=\($0.x),\($0.y),\($0.width)x\($0.height)"
        } ?? ""
        return " frame=\($0.width)x\($0.height) \($0.source.rawValue)\(safeArea)"
    } ?? ""
    let origin = result.description.previewOrigin.map { " preview=\($0.rawValue)" } ?? ""
    let warnings = result.description.warnings.isEmpty
        ? ""
        : " Warnings: \(result.description.warnings.map(\.code).joined(separator: ", "))."
    let required = result.description.requiresColdBoot.isEmpty
        ? "none"
        : result.description.requiresColdBoot.map(\.rawValue).joined(separator: ",")
    let coldBootHint = result.description.coldBootHint.map { " cold-boot-hint=\($0)" } ?? ""
    let fit = result.description.fitSources.map(\.rawValue).joined(separator: ",")
    let mirror = result.description.mirrorSources.map(\.rawValue).joined(separator: ",")
    let capture = result.description.runtime.captureState.map { " capture=\($0.rawValue)," } ?? ""
    return "Camera is \(result.description.runtime.state.rawValue) for \(result.deviceID);\(capture) "
        + "source=\(source), cold-boot=\(result.description.coldBootPolicy.rawValue), "
        + "requires-cold-boot=[\(required)], fit=[\(fit)], mirror=[\(mirror)], "
        + "applies-on=\(result.description.appliesOn.rawValue), "
        + "surfaces=[\(surfaces)].\(coldBootHint)\(origin)\(frame)\(warnings)"
}

private func cameraMutationDescription(
    _ action: String,
    result: CameraMutationResult,
) -> String {
    let requiredFlag = result.report.current.diagnostic?.fields
        .first(where: { $0.key == "requiredFlag" })?.value
    let guidance = requiredFlag.map { " required-flag=\($0)." } ?? ""
    return "\(action) for \(result.deviceID); state=\(result.report.current.state.rawValue), "
        + "transaction=\(result.report.disposition.rawValue).\(guidance)"
}
