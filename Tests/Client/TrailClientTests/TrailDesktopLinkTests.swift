import Foundation
import Testing

@testable import TrailClient

@Suite("TrailDesktopLink")
struct TrailDesktopLinkTests {
    @Test("the pairing link carries the attempt id as the id query")
    func pairingURLHasIDQuery() throws {
        let url = TrailDesktopLink.pairing(id: "01JABCDEF")
        #expect(url.absoluteString == "trail://pairing?id=01JABCDEF")
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "trail")
        #expect(components.host == "pairing")
        #expect(components.queryItems == [URLQueryItem(name: "id", value: "01JABCDEF")])
    }

    @Test("the device link encodes ids with reserved characters")
    func deviceURLEncodesID() throws {
        let url = TrailDesktopLink.device(id: "android-device:MOTO G54")
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.host == "device")
        #expect(components.queryItems?.count == 1)
        #expect(components.queryItems?.first?.value == "android-device:MOTO G54")
        #expect(!url.absoluteString.contains(" "))
    }
}
