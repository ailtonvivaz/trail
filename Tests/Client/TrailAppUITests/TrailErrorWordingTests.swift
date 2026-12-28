import Foundation
import Testing
import TrailAppUI
import TrailClient

@Suite("Trail startup messages")
struct TrailErrorWordingTests {
    @Test(arguments: [
        ("daemon_busy", "error.daemon_busy"),
        ("daemon_replacement_deferred", "error.daemon_replacement_deferred"),
        ("daemon_replacement_timed_out", "error.daemon_replacement_timed_out"),
        ("unknown_reason", "error.daemon_unavailable"),
    ])
    func replacementMessage(reason: String, expectedKey: String) {
        let error = TrailClientError(
            code: .daemonUnavailable, message: "Diagnostic",
            details: [.init(key: "reason", value: reason)]
        )
        #expect(TrailErrorWording.message(for: error).key == expectedKey)
    }
}
