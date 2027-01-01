import Foundation
import Testing
import TrailAppUI
import TrailClient

@Suite("Trail startup messages")
struct TrailErrorWordingTests {
    @Test("HTTP inspection errors show the reason without the service message", arguments: [
        "ios_app_not_debuggable", "ios_app_not_running", "ios_http_unavailable",
        "ios_http_cleanup_pending", "ios_http_disconnected", "javascript_unavailable",
    ])
    func inspectionReason(_ reason: String) {
        let error = TrailClientError(
            code: .capabilityUnavailable, message: "Diagnostic",
            details: [.init(key: "reason", value: reason)]
        )
        #expect(TrailErrorWording.message(for: error).key == "error.\(reason)")
    }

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
