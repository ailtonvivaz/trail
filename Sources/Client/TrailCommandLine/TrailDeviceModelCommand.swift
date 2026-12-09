import ArgumentParser
import Foundation
import TrailLogging
import TrailClient

/// Describes the 3D model the daemon serves for a running foldable; with `--out`
/// downloads it, checked against its size and sha256. The daemon finds the model on the Mac
/// (Apple's iPhone Duo model in the active Xcode); the command never reads Xcode itself.
struct DeviceModelCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "model",
        abstract: "Describe a foldable device's 3D model, or download it with --out.",
        discussion: "A device without a hinge fails capability_unavailable (reason device_not_foldable); a foldable whose model the Mac lacks fails capability_unavailable (reason model_unavailable)."
    )

    private static let logger = TrailLogger(.cli, "device-model")

    @Argument(help: "Device ID, short reference, exact name, or unique platform of a running device.")
    var device: String

    @Option(name: .long, help: "Write the model file to this path (USDZ for the iPhone Duo, the packed skin art for an Android fold).")
    var out: String?

    @Flag(name: .long, help: "With --out: replace an existing destination file.")
    var force = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let device = self.device
        let out = self.out
        let force = self.force
        let json = self.json
        try await runCommand(command: "devices.model", json: json) { environment, output in
            let destination = try out.map {
                try absoluteOutputURL($0, relativeTo: environment.currentDirectory)
            }
            let model = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Resolving the device model…"
            ) {
                try await environment.resolveDeviceModel(device)
            }
            if let destination {
                let temporary = try await withTrailProgress(
                    environment: environment,
                    json: json,
                    stage: "Downloading the device model…"
                ) {
                    try await environment.downloadDeviceModel(model)
                }
                defer { Self.remove(temporary) }
                let data = try Data(contentsOf: temporary, options: .mappedIfSafe)
                try environment.writeFile(data, destination, force)
            }
            let result = DeviceModelCommandResult(model: model, outputPath: destination?.path)
            var lines = [
                "\(model.kind.rawValue) \(model.format.rawValue) model for \(model.deviceID)",
                "Size: \(model.byteCount) bytes",
                "SHA-256: \(model.sha256)",
                "Source: \(model.sourceRevision)",
            ]
            if !model.variants.isEmpty {
                lines.append("Variants: \(model.variants.joined(separator: ", "))")
            }
            if let destination {
                lines.append("Written to \(destination.path)")
            }
            try output.success(
                command: "devices.model",
                payload: result,
                json: json,
                human: lines.joined(separator: "\n")
            )
        }
    }

    private static func remove(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            logger.debug(
                "Could not remove the downloaded device model staging file",
                ["path": .private(url.path), "error": .error(error)]
            )
        }
    }
}

private struct DeviceModelCommandResult: Encodable {
    let model: DeviceModelDescriptor
    let outputPath: String?

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case kind, format, sha256, byteCount, sourceRevision, variants, outputPath, metadata
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model.deviceID, forKey: .deviceID)
        try container.encode(model.kind, forKey: .kind)
        try container.encode(model.format, forKey: .format)
        try container.encode(model.sha256, forKey: .sha256)
        try container.encode(model.byteCount, forKey: .byteCount)
        try container.encode(model.sourceRevision, forKey: .sourceRevision)
        try container.encode(model.variants, forKey: .variants)
        try container.encodeIfPresent(outputPath, forKey: .outputPath)
        try container.encode(model.metadata, forKey: .metadata)
    }
}
