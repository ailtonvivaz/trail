import Foundation
import Testing
@testable import TrailAppUI

@Suite("Nearby pairing code input")
struct NearbyPairingCodeInputTests {
    typealias Input = NearbyPairingCodeInput

    @Test("Typing, replacing and deleting preserve leading zeros and move the cursor", arguments: [
        ("", 0, 0, "０", "0", 1),
        ("04281", 5, 0, "٦", "042816", 6),
        ("04816", 2, 0, "2", "042816", 3),
        ("042916", 3, 1, "８", "042816", 4),
        ("042816", 1, 3, "9", "0916", 2),
        ("042816", 5, 1, "", "04281", 5),
        ("042816", 0, 6, "", "", 0),
    ])
    func edit(
        text: String, start: Int, count: Int, replacement: String, expected: String, cursor: Int
    ) {
        let range = NSRange(location: start, length: count)
        #expect(Input.edit(text, range: range, replacement: replacement) == Input(text: expected, cursor: cursor))
    }

    @Test("An invalid change is rejected as a whole", arguments: [
        ("042816", 6, 0, "7"),
        ("042816", 0, 1, "x"),
        ("04281", 5, 0, "²"),
        ("04281", 5, 0, "②"),
        ("04281", 5, 0, "1️⃣"),
        ("04", 0, 2, "34"),
        ("04", -1, 0, "4"),
        ("04", 0, -1, "4"),
        ("04", 1, 2, ""),
        ("04", Int.max, 0, "4"),
        ("04", 1, Int.max, ""),
        ("０4", 0, 0, "0"),
    ])
    func rejectsInvalidEdit(text: String, start: Int, count: Int, replacement: String) {
        let range = NSRange(location: start, length: count)
        #expect(Input.edit(text, range: range, replacement: replacement) == nil)
    }

    @Test("Paste accepts six decimal digits together or in two groups", arguments: [
        "042816", "042 816", "  042 816\n", "０４２ ٨١٦", "𝟎𝟒𝟐𝟖𝟏𝟔",
    ])
    func paste(source: String) {
        #expect(Input.paste(source) == Input(text: "042816", cursor: 6))
    }

    @Test("A partial paste, excess digits or other text are rejected", arguments: [
        "", " ", "0", "04281", "0428167", "042 8167", "04 2816", "042  816", "042\n816",
        "042-816", "042x16", "04281²", "042\u{200E}816", "https://example.com/042816",
    ])
    func rejectsInvalidPaste(source: String) {
        #expect(Input.paste(source) == nil)
    }
}
