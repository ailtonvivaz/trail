import Foundation
import Testing
import TrailLogging
@testable import TrailClient

@Suite("A client error in a release log", .releaseLogging)
struct TrailClientErrorLogTests {
    @Test("is its type and its code, never its message or details")
    func writesTheCodeOnly() {
        let error = TrailClientError(
            code: .deviceNotFound,
            message: "No device named AcmeBank QA",
            details: [.init(key: "name", value: "AcmeBank QA")]
        )
        let line: TrailLogMessage = "failed \(error: error)"
        #expect(line.description.contains("TrailClientError"))
        #expect(line.description.contains(TrailClientErrorCode.deviceNotFound.rawValue))
        #expect(!line.description.contains("AcmeBank"))
    }
}
