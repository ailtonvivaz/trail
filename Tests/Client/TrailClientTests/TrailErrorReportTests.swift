import Testing
@testable import TrailClient

@Suite("Trail error report")
struct TrailErrorReportTests {
    @Test("a daemon error reads code, message, safe details, causes and correlation id, in order")
    func daemonError() {
        let report = TrailErrorReport(TrailClientError(
            code: .invalidArgument,
            message: "The application does not register\n  the route of this URL.",
            correlationID: "01KB7Q2M9X4T8VZ3N6HCRWAE5D",
            details: [
                .init(key: "reason", value: "route_not_registered"),
                .init(key: "selector", value: "SECRET"),
                .init(key: "typedText", value: "SECRET"),
                .init(key: "operation", value: "applications.open_url"),
            ],
            causes: [.applicationNotRunning]
        ))
        #expect(report.text == """
        code: invalid_argument
        message: The application does not register the route of this URL.
        reason: route_not_registered
        operation: applications.open_url
        causes: application_not_running
        correlationId: 01KB7Q2M9X4T8VZ3N6HCRWAE5D
        """)
        #expect(!report.text.contains("SECRET"))
    }

    @Test("lines appended by who copies the report come after its own")
    func appending() {
        let report = TrailErrorReport(lines: [.init(key: "code", value: "device_not_ready")])
            .appending([.init(key: "trail", value: "0.9.0 (412)")])
        #expect(report.text == "code: device_not_ready\ntrail: 0.9.0 (412)")
    }

    @Test("sensitive keys are refused by name and by fragment")
    func sensitiveKeys() {
        for key in ["pin", "value", "stderr", "authToken", "searchQuery", "userPassword"] {
            #expect(!TrailErrorReport.isPrintable(key: key))
        }
        for key in ["reason", "cause", "remediation", "candidateCount"] {
            #expect(TrailErrorReport.isPrintable(key: key))
        }
    }

    @Test("the report keeps long values whole and drops the client's placeholder correlation id")
    func wholeValuesNoPlaceholder() {
        let long = String(repeating: "x", count: 500)
        let report = TrailErrorReport(TrailClientError(code: .internal, message: long))
        #expect(report.text == "code: internal\nmessage: \(long)")
    }
}
