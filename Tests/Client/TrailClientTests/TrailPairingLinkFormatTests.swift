import Foundation
import Testing

@testable import TrailClient

@Suite("TrailPairingLinkFormat")
struct TrailPairingLinkFormatTests {
    private let items: [URLQueryItem] = [
        .init(name: "v", value: "1"),
        .init(name: "h", value: "192.168.0.2,mac.local"),
        .init(name: "k", value: "se+cret/=&x"),
        .init(name: "n", value: "Ana's Mac"),
    ]

    @Test("the universal link keeps every field, the secret included, in the fragment")
    func secretIsInTheFragment() throws {
        let text = TrailPairingLinkFormat.universalURL(items: items)
        let url = try #require(URL(string: text))
        #expect(url.scheme == "https" && url.host == "gettrail.dev" && url.path == "/pair")
        #expect(url.query == nil)
        // What an HTTP request for this URL carries: everything before the "#". No field in it.
        #expect(text.split(separator: "#", maxSplits: 1)[0] == "https://gettrail.dev/pair")
        #expect(TrailPairingLinkFormat.items(from: url) == items)
    }

    @Test("the own scheme still reads")
    func ownSchemeReads() throws {
        let url = try #require(URL(string: "trail://pair?v=1&k=abc"))
        #expect(TrailPairingLinkFormat.items(from: url) == [.init(name: "v", value: "1"), .init(name: "k", value: "abc")])
    }

    @Test("a universal link that leaks a field to the server is refused")
    func refusesServerVisibleFields() throws {
        for text in [
            "https://gettrail.dev/pair?v=1&k=abc",
            "https://gettrail.dev/pair?k=abc#v=1",
            "https://gettrail.dev/pair/k=abc#v=1",
            "https://gettrail.dev/pair",
            "https://gettrail.dev/pair#",
            "https://gettrail.dev/other#v=1",
            "https://evil.example/pair#v=1&k=abc",
            "https://gettrail.dev:8443/pair#v=1",
            "https://user@gettrail.dev/pair#v=1",
            "http://gettrail.dev/pair#v=1",
            "trail://other?v=1",
        ] {
            #expect(TrailPairingLinkFormat.items(from: try #require(URL(string: text))) == nil, "\(text)")
        }
    }
}
