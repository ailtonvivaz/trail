import Foundation
import Testing

/// Keeps the shared canvas text identical in both app catalogs.
///
/// `TrailAppUI` has no String Catalog: its views only carry keys, and each app resolves them in its main bundle.
/// A key missing from one catalog, or translated differently, would show raw or divergent text on one platform.
@Suite("TrailAppUI keys exist with equal text in both app catalogs")
struct CanvasCatalogParityTests {
    private static let languages = ["en", "pt-BR"]

    @Test("every key TrailAppUI uses is in Desktop and Mobile with equal en and pt-BR values")
    func catalogsAgreeOnCanvasKeys() throws {
        let next = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .standardizedFileURL
        let keys = try Self.usedKeys(in: next.appendingPathComponent("Sources/Client/TrailAppUI"))
        #expect(keys.count > 20, "The scan found \(keys.count) keys; the recognizer is probably broken.")

        let desktop = try Self.strings(of: next.appendingPathComponent("Apps/TrailDesktop/Resources/Localizable.xcstrings"))
        let mobile = try Self.strings(of: next.appendingPathComponent("Apps/TrailMobile/Resources/Localizable.xcstrings"))

        var violations: [String] = []
        for key in keys.sorted() {
            guard let desktopKey = Self.catalogKey(for: key, in: desktop) else {
                violations.append("\(key): missing in Desktop")
                continue
            }
            guard let mobileKey = Self.catalogKey(for: key, in: mobile) else {
                violations.append("\(key): missing in Mobile")
                continue
            }
            for language in Self.languages {
                let desktopValue = Self.value(desktop[desktopKey], language: language)
                let mobileValue = Self.value(mobile[mobileKey], language: language)
                if desktopValue == nil || mobileValue == nil {
                    violations.append("\(key): no \(language) value (Desktop: \(desktopValue != nil), Mobile: \(mobileValue != nil))")
                } else if desktopValue != mobileValue {
                    violations.append("\(key): \(language) differs (Desktop: \(desktopValue ?? ""), Mobile: \(mobileValue ?? ""))")
                }
            }
        }
        #expect(violations.isEmpty, "Align the catalogs:\n\(violations.joined(separator: "\n"))")
    }

    // MARK: - Source scan

    /// A catalog key: dotted lowercase segments, optionally followed by interpolations ("surface.mirror.attempt \(n)").
    private static let keyShape = try! NSRegularExpression(
        pattern: #"^[a-z0-9_]+(\.[a-z0-9_]+)+( \\\(.*\))*$"#
    )
    private static let literal = try! NSRegularExpression(pattern: #""((?:[^"\\]|\\.)*)""#)
    /// Literals that are not text keys even though they look like one: SF Symbol names and verbatim data.
    private static let nonKeyArguments = try! NSRegularExpression(
        pattern: #"(?:(?:systemImage|systemName|symbol|verbatim):|leading:\s*\.symbol\()\s*"(?:[^"\\]|\\.)*""#
    )
    // A symbol can be selected with a conditional on the next line. Only the first argument is a name.
    private static let imageName = try! NSRegularExpression(pattern: #"\bDeviceSymbol\.image\(\s*[^,()]*"#)

    @Test("A toast symbol is not a catalog key, but its title still is")
    func toastSymbolAndTitle() {
        let line = #"leading: .symbol("hand.raised"), title: "message.title""#
        let code = Self.replace(Self.nonKeyArguments, in: line, with: "")
        #expect(!code.contains("hand.raised"))
        #expect(code.contains("message.title"))
    }

    @Test("A conditional symbol name can span lines without hiding nearby text keys")
    func conditionalImageName() {
        let source = """
        DeviceSymbol.image(
            silent ? "trail.sound-off" : "trail.sound",
            variableValue: value
        ).help("sound.help")
        """
        let code = Self.replace(Self.imageName, in: source, with: "")
        #expect(!code.contains("trail.sound"))
        #expect(code.contains("sound.help"))
    }

    private static let interpolation = try! NSRegularExpression(pattern: #"\\\(.*?\)"#)

    /// Keys used by the sources, with each interpolation replaced by `%@`.
    ///
    /// Recognizer: any string literal shaped like a dotted key. Views, `LocalizedStringResource`s and the wording
    /// enums only ever carry keys in that shape (`Text("a.b")`, `Label("a.b", …)`, `title: "a.b"`, `case x: "a.b"`);
    /// symbol arguments (`systemImage:`, `systemName:`, `symbol:`, `var systemImage`) and `verbatim:` arguments are removed first,
    /// and comment and log lines are skipped.
    private static func usedKeys(in root: URL) throws -> Set<String> {
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var keys: Set<String> = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            let text = replace(imageName, in: source, with: "")
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"), !trimmed.contains("privacy:"), !trimmed.contains("var systemImage") else { continue }
                var code = trimmed
                code = replace(nonKeyArguments, in: code, with: "")
                for match in literal.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
                    guard let range = Range(match.range(at: 1), in: code) else { continue }
                    let candidate = String(code[range])
                    let whole = NSRange(candidate.startIndex..., in: candidate)
                    guard keyShape.firstMatch(in: candidate, range: whole) != nil else { continue }
                    keys.insert(replace(interpolation, in: candidate, with: "%@"))
                }
            }
        }
        return keys
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text),
            withTemplate: NSRegularExpression.escapedTemplate(for: template)
        )
    }

    // MARK: - Catalogs

    private static func strings(of url: URL) throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: url)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(root["strings"] as? [String: [String: Any]])
    }

    /// The catalog entry for a scanned key. An interpolated key has `%@` here but `%lld`, `%@`, … in the catalog,
    /// so it matches the catalog key with the same text before the first specifier.
    private static func catalogKey(for key: String, in catalog: [String: [String: Any]]) -> String? {
        if catalog[key] != nil { return key }
        guard let space = key.firstIndex(of: " ") else { return nil }
        let prefix = String(key[...space])
        let candidates = catalog.keys.filter { $0.hasPrefix(prefix) && $0.dropFirst(prefix.count).hasPrefix("%") }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// The comparable text of one language: the string unit, or the canonical JSON of plural/device variations.
    private static func value(_ entry: [String: Any]?, language: String) -> String? {
        guard let localization = (entry?["localizations"] as? [String: Any])?[language] as? [String: Any] else { return nil }
        if let unit = localization["stringUnit"] as? [String: Any], let value = unit["value"] as? String { return value }
        if let variations = localization["variations"],
           let data = try? JSONSerialization.data(withJSONObject: variations, options: [.sortedKeys]) {
            return String(decoding: data, as: UTF8.self)
        }
        return nil
    }
}
