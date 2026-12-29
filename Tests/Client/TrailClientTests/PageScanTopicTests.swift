import Foundation
import Testing
@testable import TrailClient

@Suite("Full-page progress in Captures")
struct PageScanTopicTests {
    @Test("A gallery snapshot reports independent counts, and an empty snapshot ends both scans")
    func scans() throws {
        let topic = TrailObservationTopic<CaptureListResult>.captures
        let active = Data("""
        {"value":{"captures":[],"pageScans":[{"deviceId":"ios:first","pages":2},{"deviceId":"android:second","pages":0}],
        "metadata":{"protocolVersion":{"major":0,"minor":9},"correlationId":"gallery"}}}
        """.utf8)
        let listing = try topic.decode(active, .value)
        #expect(listing.pageScans == [PageScan(deviceId: "ios:first", pages: 2), PageScan(deviceId: "android:second", pages: 0)])
        let idle = Data("""
        {"value":{"captures":[],"pageScans":[],"metadata":{"protocolVersion":{"major":0,"minor":9},"correlationId":"gallery"}}}
        """.utf8)
        #expect(try topic.decode(idle, .value).pageScans == [])
    }
}
