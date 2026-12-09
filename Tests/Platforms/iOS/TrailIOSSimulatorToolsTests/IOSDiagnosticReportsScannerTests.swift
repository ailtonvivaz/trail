import Foundation
import Testing
import TrailTools
@testable import TrailIOSSimulatorTools

@Suite("iOS DiagnosticReports scanner", .timeLimit(.minutes(1)))
struct IOSDiagnosticReportsScannerTests {
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Tests/Fixtures/CrashReports/ios-simulator", isDirectory: true)
    static let udid = "D5412577-3A1C-4C1A-9BD7-FCFBE3BA26FB"

    /// The real fixtures split between the folder and `Retired/`, plus files that are not this
    /// device's crashes.
    static func folders() throws -> (root: URL, scanner: IOSDiagnosticReportsScanner) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-diagnostic-reports-\(UUID().uuidString)", isDirectory: true)
        let retired = root.appendingPathComponent("Retired", isDirectory: true)
        try FileManager.default.createDirectory(at: retired, withIntermediateDirectories: true)
        for (index, kind) in ["swift-fatal", "objc-exception", "bad-access", "abort", "background-thread"].enumerated() {
            let target = (index.isMultiple(of: 2) ? root : retired).appendingPathComponent("\(kind).ips")
            try FileManager.default.copyItem(
                at: Self.fixtures.appendingPathComponent("\(kind).ips"),
                to: target
            )
        }
        let other = try String(
            contentsOf: Self.fixtures.appendingPathComponent("abort.ips"),
            encoding: .utf8
        ).replacingOccurrences(of: udid, with: "00000000-0000-0000-0000-000000000000")
        try other.write(to: root.appendingPathComponent("other-device.ips"), atomically: true, encoding: .utf8)
        try Data("garbage".utf8).write(to: root.appendingPathComponent("broken.ips"))
        try Data("{}".utf8).write(to: root.appendingPathComponent("notes.txt"))
        return (root, IOSDiagnosticReportsScanner(directories: [root, retired]))
    }

    @Test("Both folders, this device only, oldest first")
    func scansByDevice() throws {
        let (root, scanner) = try Self.folders()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(scanner.reportFiles().count == 7)
        let reports = scanner.reports(udid: Self.udid)
        #expect(reports.count == 5)
        #expect(reports.map(\.occurredAt) == reports.map(\.occurredAt).sorted())
        #expect(reports.first?.systemReportID == "5B5352F5-4D41-4DF8-BCD8-4E573BD618C6")
        #expect(scanner.reports(udid: "00000000-0000-0000-0000-000000000000").count == 1)
        #expect(scanner.reports(udid: "FFFFFFFF-0000-0000-0000-000000000000").isEmpty)
    }
}
