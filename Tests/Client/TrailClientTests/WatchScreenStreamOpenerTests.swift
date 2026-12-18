import Foundation
import Testing
@testable import TrailClient

@Suite("Watch screen stream client")
struct WatchScreenStreamOpenerTests {
    @Test("watchScreenStream rejects empty device IDs before reaching the daemon")
    func rejectsEmptyDeviceID() async throws {
        let client = TrailClient(
            clientKind: .desktop,
            clientInstanceID: "desktop-watch-test"
        )
        let error = await #expect(throws: TrailClientError.self) {
            _ = try await client.watchScreenStream(deviceID: "   ")
        }
        #expect(error?.code == .invalidArgument)
    }
}
