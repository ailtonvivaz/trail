import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif

/// One release of a Sparkle appcast.
public struct TrailUpdateItem: Codable, Hashable, Sendable {
    /// `sparkle:version`: the build number, which for Trail is the product version (`X.Y.Z`).
    public let version: TrailProductVersion
    /// `sparkle:shortVersionString`, when the feed carries it.
    public let shortVersion: String?
    public let downloadURL: URL
    /// The `length` of the enclosure in bytes.
    public let length: Int64?
    /// `sparkle:minimumSystemVersion`, e.g. `26.3`.
    public let minimumSystemVersion: String?
    /// `sparkle:channel`; `nil` is the default channel, the only one Trail offers.
    public let channel: String?

    public init(
        version: TrailProductVersion,
        shortVersion: String? = nil,
        downloadURL: URL,
        length: Int64? = nil,
        minimumSystemVersion: String? = nil,
        channel: String? = nil
    ) {
        self.version = version
        self.shortVersion = shortVersion
        self.downloadURL = downloadURL
        self.length = length
        self.minimumSystemVersion = minimumSystemVersion
        self.channel = channel
    }

    /// Whether a Mac running `host` can install this release (`sparkle:minimumSystemVersion`).
    /// A missing or unreadable minimum does not block, as in Sparkle.
    public func runs(on host: OperatingSystemVersion) -> Bool {
        guard let minimumSystemVersion,
              let minimum = Self.parseSystemVersion(minimumSystemVersion)
        else { return true }
        return (host.majorVersion, host.minorVersion, host.patchVersion)
            >= (minimum.majorVersion, minimum.minorVersion, minimum.patchVersion)
    }

    static func parseSystemVersion(_ value: String) -> OperatingSystemVersion? {
        let parts = value.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == parts.count, numbers.allSatisfy({ $0 >= 0 }) else { return nil }
        return OperatingSystemVersion(
            majorVersion: numbers[0],
            minorVersion: numbers.count > 1 ? numbers[1] : 0,
            patchVersion: numbers.count > 2 ? numbers[2] : 0
        )
    }
}

/// The installed version against the newest release of the feed.
public struct TrailUpdateStatus: Codable, Hashable, Sendable {
    public let installed: TrailProductVersion
    public let latest: TrailProductVersion
    public let isUpdateAvailable: Bool
    public let downloadURL: URL
    public let minimumSystemVersion: String?
    public let length: Int64?
    /// The newest release is newer than the installed one but needs a newer macOS than this Mac
    /// runs (`minimumSystemVersion`): it is not offered, so `isUpdateAvailable` is false.
    public let requiresNewerSystem: Bool

    public init(installed: TrailProductVersion, latest: TrailUpdateItem, requiresNewerSystem: Bool = false) {
        self.installed = installed
        self.latest = latest.version
        self.requiresNewerSystem = requiresNewerSystem
        isUpdateAvailable = installed < latest.version && !requiresNewerSystem
        downloadURL = latest.downloadURL
        minimumSystemVersion = latest.minimumSystemVersion
        length = latest.length
    }
}

public enum TrailUpdateFeedError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidFeedURL(String)
    case network(String)
    case httpStatus(Int)
    case malformedFeed(String)
    case noItems

    public var description: String {
        switch self {
        case let .invalidFeedURL(value): "The update feed URL \"\(value)\" is not valid."
        case let .network(reason): "The update feed could not be reached: \(reason)"
        case let .httpStatus(code): "The update feed answered HTTP \(code)."
        case let .malformedFeed(reason): "The update feed is malformed: \(reason)"
        case .noItems: "The update feed lists no release."
        }
    }
}

/// Reads the Sparkle appcast Trail publishes with each release and says whether a newer Trail
/// exists. One piece for the CLI (`trail update`); no poll, it runs only when called.
public enum TrailUpdateFeed {
    public static let defaultFeedURL = "https://github.com/ailtonvivaz/trail/releases/latest/download/appcast.xml"
    /// Overrides the feed (tests and the end-to-end rehearsal against a local appcast).
    public static let feedURLEnvironmentKey = "TRAIL_UPDATE_FEED_URL"
    public static let defaultTimeout: TimeInterval = 15

    public static func feedURL(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URL {
        let override = environment[feedURLEnvironmentKey]?.trimmingCharacters(in: .whitespaces)
        let value = override.flatMap { $0.isEmpty ? nil : $0 } ?? defaultFeedURL
        guard let url = URL(string: value), url.scheme != nil else {
            throw TrailUpdateFeedError.invalidFeedURL(value)
        }
        return url
    }

    /// Downloads the feed and compares its newest release with `installed`.
    public static func check(
        installed: TrailProductVersion = .current,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = defaultTimeout,
        session: URLSession = .shared,
        hostSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) async throws -> TrailUpdateStatus {
        let data = try await fetch(try feedURL(environment: environment), timeout: timeout, session: session)
        return try status(installed: installed, feed: data, hostSystemVersion: hostSystemVersion)
    }

    public static func fetch(
        _ url: URL,
        timeout: TimeInterval = defaultTimeout,
        session: URLSession = .shared
    ) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("application/xml, text/xml", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw TrailUpdateFeedError.network(error.localizedDescription)
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw TrailUpdateFeedError.httpStatus(http.statusCode)
        }
        return data
    }

    /// Pure: the status of `installed` against the feed, for a Mac running `hostSystemVersion`.
    /// The offer is the newest release of the default channel this Mac can run. When a newer
    /// release exists that needs a newer macOS, the status says so instead of offering it.
    public static func status(
        installed: TrailProductVersion,
        feed: Data,
        hostSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) throws -> TrailUpdateStatus {
        let candidates = try defaultChannelItems(in: feed)
        guard let newest = candidates.max(by: { $0.version < $1.version }) else {
            throw TrailUpdateFeedError.malformedFeed("no item has a valid X.Y.Z version and a download URL")
        }
        let compatible = candidates.filter { $0.runs(on: hostSystemVersion) }
        let newestCompatible = compatible.max(by: { $0.version < $1.version })
        if let newestCompatible, installed < newestCompatible.version {
            return TrailUpdateStatus(installed: installed, latest: newestCompatible)
        }
        if installed < newest.version, !newest.runs(on: hostSystemVersion) {
            return TrailUpdateStatus(installed: installed, latest: newest, requiresNewerSystem: true)
        }
        return TrailUpdateStatus(installed: installed, latest: newestCompatible ?? newest)
    }

    /// Pure: the item with the highest version of the default channel, whatever its position in
    /// the feed and the macOS it needs. Items without a valid `X.Y.Z` version or a download URL
    /// are skipped, and so are items of another `sparkle:channel`; a feed with items but none
    /// usable is malformed.
    public static func newestItem(in feed: Data) throws -> TrailUpdateItem {
        guard let newest = try defaultChannelItems(in: feed).max(by: { $0.version < $1.version }) else {
            throw TrailUpdateFeedError.malformedFeed("no item has a valid X.Y.Z version and a download URL")
        }
        return newest
    }

    private static func defaultChannelItems(in feed: Data) throws -> [TrailUpdateItem] {
        let rawItems = try AppcastParser().parse(feed)
        guard !rawItems.isEmpty else { throw TrailUpdateFeedError.noItems }
        return rawItems.compactMap(\.item).filter { item in
            guard let channel = item.channel else { return true }
            return channel.isEmpty
        }
    }
}

private struct RawItem {
    var version: String?
    var shortVersion: String?
    var url: String?
    var length: String?
    var minimumSystemVersion: String?
    var channel: String?

    var item: TrailUpdateItem? {
        guard let version = version?.trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isProductVersion(version),
              let url = url.flatMap({ URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
              url.scheme != nil
        else { return nil }
        return TrailUpdateItem(
            version: TrailProductVersion(version),
            shortVersion: shortVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
            downloadURL: url,
            length: length.flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) },
            minimumSystemVersion: minimumSystemVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
            channel: channel?.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private static func isProductVersion(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
    }
}

private final class AppcastParser: NSObject, XMLParserDelegate {
    private var items: [RawItem] = []
    private var current: RawItem?
    private var text = ""

    func parse(_ data: Data) throws -> [RawItem] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription ?? "unreadable XML"
            throw TrailUpdateFeedError.malformedFeed(reason)
        }
        return items
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        text = ""
        switch elementName {
        case "item":
            current = RawItem()
        case "enclosure":
            guard current != nil else { return }
            current?.url = attributeDict["url"]
            current?.length = attributeDict["length"]
            if let version = attributeDict["sparkle:version"] { current?.version = version }
            if let short = attributeDict["sparkle:shortVersionString"] { current?.shortVersion = short }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        switch elementName {
        case "item":
            if let current { items.append(current) }
            current = nil
        case "sparkle:version":
            current?.version = text
        case "sparkle:shortVersionString":
            current?.shortVersion = text
        case "sparkle:minimumSystemVersion":
            current?.minimumSystemVersion = text
        case "sparkle:channel":
            current?.channel = text
        default:
            break
        }
        text = ""
    }
}
