import Foundation
import TrailLogging
import MCP
import TrailClient

/// Trail state an agent can read by address instead of through a tool: one device, one
/// Capture of the gallery. Read on demand from the daemon; nothing is pushed (no subscribe).
struct TrailMCPStateResources: Sendable {
    static let devicePrefix = "trail://devices/"
    static let capturePrefix = "trail://captures/"

    static let templates: [Resource.Template] = [
        Resource.Template(
            uriTemplate: devicePrefix + "{deviceId}",
            name: "trail-device",
            title: "Trail device",
            description: "One device as Trail sees it now: platform, name, runtime, state and whether its Session is ready.",
            mimeType: "application/json",
            annotations: .init(audience: [.assistant], priority: 0.5)
        ),
        Resource.Template(
            uriTemplate: capturePrefix + "{captureId}",
            name: "trail-capture",
            title: "Trail capture",
            description: "One Capture of the gallery: its record and, for an image, the screen it kept.",
            mimeType: "application/json",
            annotations: .init(audience: [.assistant, .user], priority: 0.5)
        ),
    ]

    let client: any TrailMCPClient
    let logger: TrailLogger

    /// The resource at `uri`, or nil when the address is not Trail state.
    func read(uri: String) async throws -> ReadResource.Result? {
        if let deviceID = Self.identifier(in: uri, after: Self.devicePrefix) {
            let list = try await client.devices()
            guard let device = list.devices.first(where: { $0.deviceID == deviceID }) else {
                throw MCPError.invalidParams("No device \(deviceID). list_devices lists the devices.")
            }
            return ReadResource.Result(contents: [
                .text(try Self.json(device), uri: uri, mimeType: "application/json"),
            ])
        }
        if let captureID = Self.identifier(in: uri, after: Self.capturePrefix) {
            let capture = try await client.readCapture(.id(captureID)).capture
            var contents: [Resource.Content] = [
                .text(try Self.json(capture), uri: uri, mimeType: "application/json"),
            ]
            if let image = capture.image {
                do {
                    let png = try Data(contentsOf: capture.url(image.file))
                    contents.append(.binary(png, uri: uri, mimeType: "image/png"))
                } catch {
                    logger.debug(
                        "Capture image not attached to its resource",
                        ["error.type": .type(of: error)]
                    )
                }
            }
            return ReadResource.Result(contents: contents)
        }
        return nil
    }

    /// A `resource_link` to a Capture, so an agent can cite or reread it without carrying it.
    static func link(to capture: Capture) -> Tool.Content {
        .resourceLink(
            uri: capturePrefix + capture.captureID,
            name: capture.name,
            title: capture.title,
            description: "\(capture.kind.rawValue) Capture at \(capture.path)",
            mimeType: "application/json"
        )
    }

    static func identifier(in uri: String, after prefix: String) -> String? {
        guard uri.hasPrefix(prefix) else { return nil }
        let raw = String(uri.dropFirst(prefix.count))
        guard let identifier = raw.removingPercentEncoding,
              !identifier.isEmpty, !identifier.contains("/"), identifier.utf8.count <= 1_024
        else { return nil }
        return identifier
    }

    private static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
