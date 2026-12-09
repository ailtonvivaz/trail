import Foundation
import Testing

/// Keeps the shared client UI the same on every platform.
///
/// A feature decides by connection mode and capabilities, never by platform: only the
/// adapters in `TrailAppUI/Platform` may ask which OS they run on.
@Suite("TrailAppUI asks the platform only in Platform/")
struct PlatformBoundaryTests {
    @Test("no #if os outside Platform/")
    func platformChecksStayInPlatform() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Client/TrailAppUI")
            .standardizedFileURL
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var scanned = 0
        var violations: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            scanned += 1
            let relative = String(url.standardizedFileURL.path.dropFirst(root.path.count + 1))
            guard !relative.hasPrefix("Platform/") else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.contains("#if os(") || line.contains("#elseif os(") {
                violations.append("\(relative):\(index + 1)")
            }
        }
        #expect(scanned > 0, "The scan found no sources to read.")
        #expect(violations.isEmpty, "Ask the platform in TrailAppUI/Platform:\n\(violations.joined(separator: "\n"))")
    }
}
