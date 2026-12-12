import Foundation
import Testing
import TrailAppUI
import TrailClient
@testable import TrailDesktop

@Suite("Device presence identity")
struct DevicePresenceIdentityTests {
    @Test("Named clients show their name; unnamed clients fall back to their localized kind")
    func clientDisplayName() {
        let named = TrailClientAuthor(kind: .mcp, instanceID: "1", name: "Claude Code")
        #expect(named.displayName == "Claude Code")

        let cli = TrailClientAuthor(kind: .cli, instanceID: "2", name: nil)
        var english = cli.kindTitle
        english.locale = Locale(identifier: "en")
        #expect(String(localized: english) == "CLI")
    }
}
