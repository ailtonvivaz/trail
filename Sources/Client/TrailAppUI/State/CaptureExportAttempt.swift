import Foundation
import TrailClient

/// Identifies the single render requested by a window, even if another window exports
/// the same capture or a package with the same ID is opened elsewhere.
public struct CaptureExportAttempt: Equatable, Sendable {
    public let id: String
    public private(set) var progress: Double?
    private let captureID: String
    private let kind: CaptureKind
    private let path: String

    public init(capture: Capture) {
        id = UUID().uuidString
        captureID = capture.captureID
        kind = capture.kind
        path = capture.path
    }

    public func receipt(in value: Capture) -> CaptureExportStatus? {
        guard value.id == captureID, value.kind == kind, value.path == path else { return nil }
        return value.exports?.first { $0.exportID == id }
    }

    public mutating func receive(_ value: Capture) {
        guard let percent = receipt(in: value)?.progress, (0 ... 100).contains(percent) else { return }
        progress = max(progress ?? 0, Double(percent) / 100)
    }

    /// Submit once. If the host may still be writing, only a read of this attempt
    /// can supply the file to the save panel.
    @MainActor
    public func run(
        options: CaptureExportOptions,
        submit: (CaptureExportOptions) async throws -> CaptureExport,
        recover: () async throws -> CaptureExportStatus?
    ) async throws -> CaptureExport {
        var request = options
        request.exportID = id
        let file: CaptureExport
        do {
            file = try await submit(request)
        } catch let error as TrailClientError where error.code == .timeout &&
            error.details.contains(where: { $0.key == "exportId" && $0.value == id }) {
            try Task.checkCancellation()
            guard let status = try await recover(), status.exportID == id, status.phase == .completed,
                  let result = status.result, result.exportID == id else { throw error }
            file = result
        }
        try Task.checkCancellation()
        // A direct reply from an older host can lack an export ID.
        guard file.captureID == captureID, file.kind == kind, file.exportID == nil || file.exportID == id else {
            throw TrailClientError(code: .protocolMismatch, message: "The reply belongs to a different export.")
        }
        return file
    }
}
