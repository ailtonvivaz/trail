#if !canImport(ImageIO) && !(canImport(JPEG) && canImport(PNG))
    import Foundation

    /// No image codec on this host (Windows): only the native PNG leaves Trail.
    enum ScreenImageReducer {
        static func reduce(_ png: Data, maxSide: Int, format: ScreenImageFormat, quality: Double) throws -> Data {
            throw TrailClientError(
                code: .capabilityUnavailable,
                message: "Reducing a screenshot is not available on this host; ask for resolution native."
            )
        }
    }
#endif
