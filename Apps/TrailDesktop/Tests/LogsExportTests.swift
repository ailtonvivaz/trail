import Foundation
import Testing
@testable import TrailDesktop

@Suite("Desktop log export")
struct LogsExportTests {
    @Test("Newest-first records export raw source lines in chronological order")
    func chronologicalRawContents() {
        let records = [
            record(id: 3, raw: "newest", message: "parsed newest"),
            record(id: 2, raw: "middle", message: "parsed middle"),
            record(id: 1, raw: "oldest", message: "parsed oldest"),
        ]

        #expect(DesktopLogExport.contents(recordsNewestFirst: records) == """
        oldest
        middle
        newest

        """)
        #expect(DesktopLogExport.contents(recordsNewestFirst: []) == "")
    }

    @Test("Suggested filenames are stable log-safe ISO timestamps")
    func suggestedFilename() {
        let filename = DesktopLogExport.suggestedFilename(at: Date(timeIntervalSince1970: 0))

        #expect(filename == "trail-logs-1970-01-01T00-00-00.000Z.log")
        #expect(!filename.contains(":"))
    }

    private func record(id: UInt64, raw: String, message: String) -> DesktopLogRecord {
        DesktopLogRecord(
            id: id,
            sourceSequence: nil,
            entry: DesktopLogEntry(raw: raw, severity: .info, message: message)
        )
    }
}
