import Foundation

/// How a screenshot leaves Trail for an agent: the same choice for the MCP result and the CLI file.
public enum ScreenImageResolution: String, CaseIterable, Codable, Sendable {
    /// Longest side 1024 px, JPEG quality 0.75: enough to read the screen at a fraction of the bytes.
    case `default`
    /// The captured PNG, untouched.
    case native

    public static let reducedMaxSide = 1024
    public static let reducedQuality = 0.75
}

/// The encoding of a reduced screenshot. `native` is always the captured PNG.
public enum ScreenImageFormat: Sendable {
    case png
    case jpeg

    var mimeType: String { self == .png ? "image/png" : "image/jpeg" }
    var fileExtension: String { self == .png ? "png" : "jpg" }
}

/// The bytes an agent receives, with the type they are in.
public struct DeliveredScreenImage: Hashable, Sendable {
    public let data: Data
    public let mimeType: String
    public let fileExtension: String
}

extension ScreenCapture {
    /// The screenshot as delivered: the vision simulation (when asked) is applied to the full
    /// frame first, then the frame is reduced unless `resolution` is `native`.
    public func deliveredImage(
        simulating simulation: VisualAccessibilitySimulation? = nil,
        resolution: ScreenImageResolution = .default,
        format: ScreenImageFormat = .jpeg
    ) throws -> DeliveredScreenImage {
        let source = try simulation.map { try png(simulating: $0) } ?? png
        switch resolution {
        case .native:
            guard format == .png else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "The native resolution is the captured PNG; use a .png path or drop resolution native."
                )
            }
            return DeliveredScreenImage(data: source, mimeType: "image/png", fileExtension: "png")
        case .default:
            return DeliveredScreenImage(
                data: try Self.reduced(
                    from: source,
                    maxSide: ScreenImageResolution.reducedMaxSide,
                    format: format,
                    quality: ScreenImageResolution.reducedQuality
                ),
                mimeType: format.mimeType,
                fileExtension: format.fileExtension
            )
        }
    }

    /// Scales the image down so its longest side is at most `maxSide` (never up) and encodes it
    /// (`quality` applies to JPEG only). The host's `ScreenImageReducer` does the work.
    public static func reduced(
        from png: Data,
        maxSide: Int,
        format: ScreenImageFormat,
        quality: Double
    ) throws -> Data {
        try ScreenImageReducer.reduce(png, maxSide: maxSide, format: format, quality: quality)
    }
}

extension ScreenImageReducer {
    static func unreadable() -> TrailClientError {
        TrailClientError(
            code: .invalidArgument,
            message: "The screenshot is not a readable image.",
            details: [.init(key: "field", value: "png")]
        )
    }
}
