import Foundation
import TrailAppUI
import TrailClient
import TrailMirror

/// The gallery the daemon keeps: images and videos of a device, the same ones the
/// CLI and MCP capture, list and export; and `.trailcapture` packages opened from anywhere.
struct DesktopGallery: Sendable {
    let captures: [Capture]
    var scans: [PageScan] = []
}

protocol DesktopCaptureServicing: DeviceArtServicing {
    func startCapture(deviceID: String, kind: CaptureKind, applicationID: String?) async throws -> Capture
    func stopCapture(captureID: String) async throws -> Capture
    func captures() async throws -> [Capture]
    /// The gallery the daemon pushes (`captures` topic): the current list, then every change from
    /// any client. The client below reconnects and resubscribes on its own.
    func observeCaptures() async -> AsyncThrowingStream<DesktopObserved<DesktopGallery>, any Error>
    func exportCapture(_ reference: CaptureReference, options: CaptureExportOptions) async throws -> CaptureExport
    func readCapture(path: String) async throws -> Capture
    func importCapture(path: String) async throws -> CaptureImportResult
    func deleteCaptures(captureIDs: [String]) async throws -> [String]
    func appendCaptureViews(deviceID: String, views: [CaptureView]) async throws
    /// The foldable model to draw a video of `deviceID` in 3D: the daemon's (it reads the Mac's
    /// Xcode), or the one kept from earlier when the device is off; nil when there is none.
    func foldModel(forCaptureOf deviceID: String) async -> URL?
}

extension DesktopCaptureServicing {
    /// Services without the observation channel: one listing, then the end. Never a timer.
    func observeCaptures() async -> AsyncThrowingStream<DesktopObserved<DesktopGallery>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                do {
                    continuation.yield(.value(DesktopGallery(captures: try await service.captures())))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }
}

extension TrailDesktopService: DesktopCaptureServicing {
    func observeCaptures() async -> AsyncThrowingStream<DesktopObserved<DesktopGallery>, any Error> {
        Self.desktopObservation(client.observe(.captures), topic: "captures") {
            DesktopGallery(captures: $0.captures, scans: $0.pageScans ?? [])
        }
    }

    func startCapture(deviceID: String, kind: CaptureKind, applicationID: String?) async throws -> Capture {
        try await client.startCapture(deviceID: deviceID, kind: kind, applicationID: applicationID).capture
    }

    func stopCapture(captureID: String) async throws -> Capture {
        try await client.stopCapture(captureID: captureID).capture
    }

    func captures() async throws -> [Capture] {
        try await client.listCaptures().captures
    }

    func exportCapture(_ reference: CaptureReference, options: CaptureExportOptions) async throws -> CaptureExport {
        try await client.exportCapture(reference, options: options).export
    }

    func readCapture(path: String) async throws -> Capture {
        try await client.readCapture(.path(path)).capture
    }

    func importCapture(path: String) async throws -> CaptureImportResult {
        try await client.importCapture(path: path)
    }

    func foldModel(forCaptureOf deviceID: String) async -> URL? {
        await Self.foldModel(forCaptureOf: deviceID, client: client)
    }

    @MainActor
    private static func foldModel(forCaptureOf deviceID: String, client: TrailClient) async -> URL? {
        do {
            return try await deviceModels.model(for: deviceID, client: client)
        } catch {
            DesktopLog.runtime.debug(
                "Fold model for a capture from the kept models device=\(deviceID, privacy: .id) \(error: error)"
            )
            return deviceModels.latestModel
        }
    }

    func deleteCaptures(captureIDs: [String]) async throws -> [String] {
        try await client.deleteCaptures(captureIDs: captureIDs).deleted
    }

    func appendCaptureViews(deviceID: String, views: [CaptureView]) async throws {
        _ = try await client.appendCaptureViews(deviceID: deviceID, views: views)
    }
}
