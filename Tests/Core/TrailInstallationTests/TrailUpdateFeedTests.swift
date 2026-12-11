import Foundation
import Testing
import TrailInstallation

struct TrailUpdateFeedTests {
    private static func feed(_ items: String) -> Data {
        Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel><title>Trail</title>\(items)</channel>
        </rss>
        """.utf8)
    }

    private static func item(_ version: String, minimum: String? = "26.3") -> String {
        """
        <item>
          <title>Trail \(version)</title>
          <sparkle:minimumSystemVersion>\(minimum ?? "")</sparkle:minimumSystemVersion>
          <enclosure url="https://example.com/Trail-\(version).dmg" length="1234"
                     type="application/octet-stream" sparkle:version="\(version)"
                     sparkle:shortVersionString="\(version)" sparkle:edSignature="abc"/>
        </item>
        """
    }

    @Test func readsOneItem() throws {
        let item = try TrailUpdateFeed.newestItem(in: Self.feed(Self.item("0.1.1")))
        #expect(item.version == TrailProductVersion("0.1.1"))
        #expect(item.shortVersion == "0.1.1")
        #expect(item.downloadURL.absoluteString == "https://example.com/Trail-0.1.1.dmg")
        #expect(item.length == 1234)
        #expect(item.minimumSystemVersion == "26.3")
    }

    @Test func picksNewestByVersionNotByOrder() throws {
        let data = Self.feed(Self.item("0.1.9") + Self.item("0.1.10") + Self.item("0.1.2"))
        #expect(try TrailUpdateFeed.newestItem(in: data).version == TrailProductVersion("0.1.10"))
    }

    @Test func readsVersionFromElement() throws {
        let data = Self.feed("""
        <item>
          <sparkle:version>0.2.0</sparkle:version>
          <sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>
          <enclosure url="https://example.com/Trail.dmg" length="9"/>
        </item>
        """)
        let item = try TrailUpdateFeed.newestItem(in: data)
        #expect(item.version == TrailProductVersion("0.2.0"))
        #expect(item.minimumSystemVersion == nil)
    }

    @Test func missingVersionIsMalformed() {
        let data = Self.feed(#"<item><enclosure url="https://example.com/Trail.dmg" length="9"/></item>"#)
        #expect(throws: TrailUpdateFeedError.self) { try TrailUpdateFeed.newestItem(in: data) }
    }

    @Test func skipsUnusableItemsWhenAnotherIsValid() throws {
        let broken = #"<item><enclosure url="https://example.com/x.dmg" sparkle:version="beta"/></item>"#
        let data = Self.feed(broken + Self.item("0.1.1"))
        #expect(try TrailUpdateFeed.newestItem(in: data).version == TrailProductVersion("0.1.1"))
    }

    @Test func malformedXMLThrows() {
        #expect(throws: TrailUpdateFeedError.self) {
            try TrailUpdateFeed.newestItem(in: Data("<rss><channel><item></rss>".utf8))
        }
    }

    @Test func feedWithoutItemsThrowsNoItems() {
        #expect(throws: TrailUpdateFeedError.noItems) {
            try TrailUpdateFeed.newestItem(in: Self.feed(""))
        }
    }

    @Test func comparesAgainstInstalled() throws {
        let data = Self.feed(Self.item("0.1.1"))
        // A Mac on the feed's minimum: the host's own version is the kernel's off the Mac.
        let mac = OperatingSystemVersion(majorVersion: 26, minorVersion: 3, patchVersion: 0)
        let older = try TrailUpdateFeed.status(installed: TrailProductVersion("0.1.0"), feed: data, hostSystemVersion: mac)
        #expect(older.isUpdateAvailable)
        #expect(older.latest == TrailProductVersion("0.1.1"))
        #expect(older.downloadURL.absoluteString == "https://example.com/Trail-0.1.1.dmg")
        let equal = try TrailUpdateFeed.status(installed: TrailProductVersion("0.1.1"), feed: data, hostSystemVersion: mac)
        #expect(!equal.isUpdateAvailable)
        let newer = try TrailUpdateFeed.status(installed: TrailProductVersion("0.2.0"), feed: data, hostSystemVersion: mac)
        #expect(!newer.isUpdateAvailable)
    }

    @Test func feedURLDefaultsAndOverrides() throws {
        #expect(try TrailUpdateFeed.feedURL(environment: [:]).absoluteString == TrailUpdateFeed.defaultFeedURL)
        let override = try TrailUpdateFeed.feedURL(
            environment: [TrailUpdateFeed.feedURLEnvironmentKey: "http://127.0.0.1:8000/appcast.xml"]
        )
        #expect(override.absoluteString == "http://127.0.0.1:8000/appcast.xml")
        #expect(throws: TrailUpdateFeedError.self) {
            try TrailUpdateFeed.feedURL(environment: [TrailUpdateFeed.feedURLEnvironmentKey: "not a url"])
        }
    }
}

struct TrailInstallationChannelAppBundleTests {
    @Test func findsEnclosingApp() {
        let executable = URL(fileURLWithPath: "/Applications/Trail.app/Contents/MacOS/trail")
        #expect(TrailInstallationChannel.appBundle(executable: executable)?.path == "/Applications/Trail.app")
        #expect(TrailInstallationChannel.appBundle(executable: URL(fileURLWithPath: "/usr/local/bin/trail")) == nil)
        #expect(TrailInstallationChannel.appBundle(executable: nil) == nil)
    }
}

extension TrailUpdateFeedTests {
    private static func channelItem(_ version: String, channel: String) -> String {
        item(version).replacingOccurrences(of: "<sparkle:minimumSystemVersion>", with: "<sparkle:channel>\(channel)</sparkle:channel><sparkle:minimumSystemVersion>")
    }

    private static let host = OperatingSystemVersion(majorVersion: 26, minorVersion: 4, patchVersion: 0)

    @Test func skipsNonDefaultChannel() throws {
        let data = Self.feed(Self.item("0.1.1") + Self.channelItem("0.2.0", channel: "beta"))
        #expect(try TrailUpdateFeed.newestItem(in: data).version == TrailProductVersion("0.1.1"))
        let status = try TrailUpdateFeed.status(installed: TrailProductVersion("0.1.0"), feed: data, hostSystemVersion: Self.host)
        #expect(status.latest == TrailProductVersion("0.1.1"))
    }

    @Test func offersNewestReleaseTheHostCanRun() throws {
        let data = Self.feed(Self.item("0.1.1", minimum: "26.3") + Self.item("0.2.0", minimum: "27.0"))
        let status = try TrailUpdateFeed.status(installed: TrailProductVersion("0.1.0"), feed: data, hostSystemVersion: Self.host)
        #expect(status.latest == TrailProductVersion("0.1.1"))
        #expect(status.isUpdateAvailable)
        #expect(!status.requiresNewerSystem)
    }

    @Test func reportsNewerSystemRequirement() throws {
        let data = Self.feed(Self.item("0.1.1", minimum: "27.0"))
        let status = try TrailUpdateFeed.status(installed: TrailProductVersion("0.1.0"), feed: data, hostSystemVersion: Self.host)
        #expect(status.latest == TrailProductVersion("0.1.1"))
        #expect(status.requiresNewerSystem)
        #expect(!status.isUpdateAvailable)
        #expect(status.minimumSystemVersion == "27.0")
    }

    @Test func installedAtNewestIsNotASystemProblem() throws {
        let data = Self.feed(Self.item("0.1.1", minimum: "27.0"))
        let status = try TrailUpdateFeed.status(installed: TrailProductVersion("0.1.1"), feed: data, hostSystemVersion: Self.host)
        #expect(!status.requiresNewerSystem)
        #expect(!status.isUpdateAvailable)
    }
}
