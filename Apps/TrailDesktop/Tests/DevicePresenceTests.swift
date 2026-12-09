import Foundation
import Testing
import TrailAppUI
import TrailClient
@testable import TrailDesktop

@Suite("Device presence sentence")
struct DevicePresenceSentenceTests {
    private static func driver(_ id: String, _ name: String?, kind: TrailClientKind = .mcp) -> DeviceDriver {
        DeviceDriver(
            client: TrailClientAuthor(kind: kind, instanceID: id, name: name),
            active: true,
            sinceMonotonicNanoseconds: 0
        )
    }

    @Test("The sentence names the lead, then the next, then counts the rest")
    func sentenceByDriverCount() {
        func text(_ drivers: [DeviceDriver]) -> String? {
            // In English whatever the Mac's language: the expectations below are the en copy.
            DevicePresenceSentence.using(drivers).map { resource in
                var english = resource
                english.locale = Locale(identifier: "en")
                return String(localized: english)
            }
        }
        let claude = Self.driver("1", "Claude Code")
        let codex = Self.driver("2", "Codex")
        let cli = Self.driver("3", nil, kind: .cli)
        let cursor = Self.driver("4", "Cursor")
        let other = Self.driver("5", "Zed")
        #expect(text([]) == nil)
        #expect(text([claude]) == "Claude Code is using this device")
        #expect(text([codex, claude]) == "Codex and Claude Code are using this device")
        // An unnamed client is its kind's title.
        #expect(text([cli, claude, codex]) == "CLI and 2 more are using this device")
        #expect(text([claude, codex, cli, cursor, other]) == "Claude Code and 4 more are using this device")
    }
}
