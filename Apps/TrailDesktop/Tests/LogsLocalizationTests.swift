import Foundation
import Testing
@testable import TrailDesktop

@Suite("Logs localization")
struct LogsLocalizationTests {
    @Test("Logs interpolation keys match the String Catalog")
    func interpolationKeys() {
        let count = 12
        let pending = LocalizedStringResource("logs.pending \(count)")
        #expect(pending.key == "logs.pending %lld")

        let dropped = LocalizedStringResource("logs.dropped \(count)")
        #expect(dropped.key == "logs.dropped %lld")

        let attempt = 2
        let reconnecting = LocalizedStringResource("logs.status.reconnecting \(attempt)")
        #expect(reconnecting.key == "logs.status.reconnecting %lld")

        let filter = "level:error"
        let removeFilter = LocalizedStringResource("logs.remove_filter \(filter)")
        #expect(removeFilter.key == "logs.remove_filter %@")
    }

    @Test("Logs anchored status uses the catalog key")
    func anchoredStatusKey() {
        let anchored = LocalizedStringResource("logs.status.viewing_earlier")
        #expect(anchored.key == "logs.status.viewing_earlier")
    }
}
