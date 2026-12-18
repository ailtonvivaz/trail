import Foundation
import Testing
@testable import TrailClient

@Suite("Watch screen stream opener")
struct WatchScreenStreamOpenerTests {
    @Test("A holder folder without a running daemon fails holder_not_running and stays untouched")
    func holderNotRunning() async throws {
        let holderHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: holderHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: holderHome) }

        let error = await #expect(throws: TrailClientError.self) {
            _ = try await SystemTrailClientScreenStreamOpener().openWatching(
                holderDataHome: holderHome,
                deviceID: "ios-simulator:00000000-0000-0000-0000-000000000001",
                clientKind: .desktop,
                clientInstanceID: "desktop-watch-test",
                clientName: nil
            )
        }
        let failure = try #require(error)
        #expect(failure.code == TrailClientErrorCode.daemonUnavailable)
        let reasons = failure.details.filter { $0.key == "reason" }.map(\.value)
        #expect(reasons == ["holder_not_running"])
        // Only read: nothing is created in the other Trail's folder.
        #expect(try FileManager.default.contentsOfDirectory(atPath: holderHome.path).isEmpty)
    }
}
