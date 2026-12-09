import Foundation
import TrailClient
import TrailMirror

/// The paired Mac's daemon as the mirror's host. Nothing is started here (the Mac runs the
/// daemon), and the remote listener offers no finite input fallback: a command the stream could
/// not carry fails.
struct RemoteMirrorStreamHost: MirrorStreamHosting {
    let client: TrailClient

    func openScreenStream(deviceID: String) async throws -> ScreenStream {
        try await client.openScreenStream(deviceID: deviceID)
    }

    func ensureDaemon() async throws {
        _ = try await client.ensureDaemon()
    }

    func performFinite(_: ScreenStreamCommand, deviceID _: String, after error: any Error) async throws {
        throw error
    }
}
