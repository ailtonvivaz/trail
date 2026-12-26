import Foundation
import Testing

/// A symbol name is text, so the compiler does not see a wrong one: the icon would be missing on screen.
@Suite("Every trail icon the apps name exists")
struct IconNameTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let catalogs = [
        "Design/Icons/Generated/Apple/Symbols.xcassets",
        "Sources/Client/TrailMirror/Resources/Symbols.xcassets",
        "Apps/TrailDesktop/Resources/Symbols.xcassets",
    ]
    private static let sources = [
        "Apps/TrailDesktop/Sources", "Apps/TrailMobile/Sources", "Sources/Client/TrailAppUI", "Sources/Client/TrailMirror",
    ]

    @Test("each \"trail.…\" name is in a symbol catalog, and none is drawn as a system symbol")
    func namesExist() throws {
        let known = try Set(Self.catalogs.flatMap { catalog in
            try FileManager.default.contentsOfDirectory(atPath: Self.root.appending(path: catalog).path)
                .filter { $0.hasSuffix(".symbolset") }.map { String($0.dropLast(".symbolset".count)) }
        })
        let name = /"(trail\.[a-z0-9.\-]+)"/
        let system = /system(?:Name|SymbolName): "trail\./
        var used = 0
        var wrong: [String] = []
        for folder in Self.sources {
            let files = try #require(FileManager.default.enumerator(at: Self.root.appending(path: folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") {
                    guard !line.drop(while: \.isWhitespace).hasPrefix("//") else { continue }
                    let names = line.matches(of: name).map { String($0.1) }
                    used += names.count
                    wrong += names.filter { !known.contains($0) }.map { "\(file.lastPathComponent): no icon is named \($0)" }
                    if line.contains(system) { wrong.append("\(file.lastPathComponent): draw it with `symbol:`: \(line)") }
                }
            }
        }
        #expect(used > 100, "The scan found \(used) names; it is probably broken.")
        #expect(wrong.isEmpty, "\(wrong.joined(separator: "\n"))")
    }
}
