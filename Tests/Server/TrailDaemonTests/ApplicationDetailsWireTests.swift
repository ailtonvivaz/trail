import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Application details on the wire", .timeLimit(.minutes(1)))
struct ApplicationDetailsWireTests {
    @Test("dataAccess and distribution cross the wire")
    func carriesFields() throws {
        let details = ApplicationDetails(
            application: try InstalledApplication(applicationID: "com.example.Sample", name: "Sample", isSystem: false),
            dataAccess: .documents,
            distribution: .adHoc
        )
        let current = DaemonWireMapper.applicationDetails(
            details, correlationID: "c", protocolVersion: .current)
        #expect(current.dataAccess?.rawValue == "documents")
        #expect(current.distribution?.rawValue == "adHoc")
    }
}
