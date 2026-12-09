import Foundation
import Synchronization

/// One simulator runtime Apple publishes (`downloadables[]` of the index).
public struct SimulatorDownloadable: Sendable, Hashable {
    public var build: String
    public var version: String?
    public var fileSize: Int64
    public var architectures: [String]
    /// False for a beta or release candidate (the index names them "iOS 26.4 beta 2 …").
    public var isRelease: Bool

    public init(
        build: String,
        version: String?,
        fileSize: Int64,
        architectures: [String],
        isRelease: Bool = true
    ) {
        self.isRelease = isRelease
        self.build = build
        self.version = version
        self.fileSize = fileSize
        self.architectures = architectures
    }
}

/// Fetches the raw index bytes; tests inject data.
public protocol SimulatorIndexFetching: Sendable {
    func fetch() async throws -> Data
}

public struct URLSessionSimulatorIndexFetcher: SimulatorIndexFetching {
    public static let indexURL = URL(
        string: "https://devimages-cdn.apple.com/downloads/xcode/simulators/index2.dvtdownloadableindex"
    )!

    public init() {}

    public func fetch() async throws -> Data {
        var request = URLRequest(url: Self.indexURL)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }
}

/// Apple's `index2.dvtdownloadableindex` (XML or binary plist), cached on disk.
///
/// The cache is refreshed when older than the index's own top-level `refreshInterval`
/// (seconds; 86 400 when absent). A failed refresh falls back to the stale cache, logged at
/// debug. Cache age is the file's modification date read through `FileManager`, not
/// `URL.resourceValues`, which caches.
public struct SimulatorDownloadIndex: Sendable {
    public static let platformIdentifier = "com.apple.platform.iphoneos"
    static let defaultRefreshInterval: TimeInterval = 86_400

    private let cacheFile: URL
    private let fetcher: any SimulatorIndexFetching
    private let now: @Sendable () -> Date

    public init(
        cacheFile: URL,
        fetcher: any SimulatorIndexFetching = URLSessionSimulatorIndexFetcher(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.cacheFile = cacheFile
        self.fetcher = fetcher
        self.now = now
    }

    /// The runtime for `build`, preferring an arm64 image and then the smaller one.
    public func downloadable(forBuild build: String) async -> SimulatorDownloadable? {
        Self.pick(build: build, from: await entries())
    }

    static func pick(build: String, from entries: [SimulatorDownloadable]) -> SimulatorDownloadable? {
        let matching = entries.filter { $0.build == build }
        let arm = matching.filter { $0.architectures.isEmpty || $0.architectures.contains("arm64") }
        return (arm.isEmpty ? matching : arm).min { $0.fileSize < $1.fileSize }
    }

    /// After a failed fetch the index is not asked for again this long: detection reads it on every
    /// run, and an offline Mac must not wait on the network each time.
    static let fetchRetryInterval: TimeInterval = 120
    private static let lastFailures = Mutex<[String: Date]>([:])

    public func entries() async -> [SimulatorDownloadable] {
        let cached = readCache()
        if let cached, cached.isFresh(at: now()) { return cached.parsed.entries }
        let key = cacheFile.path
        if let failedAt = Self.lastFailures.withLock({ $0[key] }),
           now().timeIntervalSince(failedAt) < Self.fetchRetryInterval {
            return cached?.parsed.entries ?? []
        }
        do {
            let data = try await fetcher.fetch()
            guard let parsed = Self.parse(data) else {
                IOSSimulatorLog.runtime.debug("The simulator index could not be parsed; using the cache if any.")
                return cached?.parsed.entries ?? []
            }
            write(data)
            Self.lastFailures.withLock { $0[key] = nil }
            return parsed.entries
        } catch {
            Self.lastFailures.withLock { $0[key] = now() }
            IOSSimulatorLog.runtime.debug(
                "The simulator index could not be fetched: \(error: error)"
            )
            return cached?.parsed.entries ?? []
        }
    }

    // MARK: - Parsing

    struct Parsed: Sendable {
        var entries: [SimulatorDownloadable]
        var refreshInterval: TimeInterval
    }

    static func parse(_ data: Data) -> Parsed? {
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            IOSSimulatorLog.runtime.debug("The simulator index is not a property list: \(error: error)")
            return nil
        }
        guard let root = object as? [String: Any],
              let downloadables = root["downloadables"] as? [[String: Any]]
        else { return nil }
        let interval = (root["refreshInterval"] as? NSNumber)?.doubleValue ?? defaultRefreshInterval
        var entries: [SimulatorDownloadable] = []
        for item in downloadables {
            guard item["platform"] as? String == platformIdentifier,
                  let simulator = item["simulatorVersion"] as? [String: Any],
                  let build = simulator["buildUpdate"] as? String,
                  let size = (item["fileSize"] as? NSNumber)?.int64Value
            else { continue }
            entries.append(SimulatorDownloadable(
                build: build,
                version: simulator["version"] as? String,
                fileSize: size,
                architectures: item["architectures"] as? [String] ?? [],
                isRelease: Self.isReleaseName(item["name"] as? String)
            ))
        }
        return Parsed(entries: entries, refreshInterval: interval > 0 ? interval : defaultRefreshInterval)
    }

    /// The index names pre-releases "iOS 27.3 beta 2 Simulator Runtime" and "iOS 26.5 Release
    /// Candidate Simulator Runtime"; a missing name counts as a release.
    static func isReleaseName(_ name: String?) -> Bool {
        guard let name = name?.lowercased() else { return true }
        return !name.contains("beta") && !name.contains("release candidate")
    }

    // MARK: - Cache

    private struct Cached {
        var parsed: Parsed
        var modified: Date

        func isFresh(at date: Date) -> Bool {
            date.timeIntervalSince(modified) < parsed.refreshInterval
        }
    }

    private func readCache() -> Cached? {
        let path = cacheFile.path
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            let data = try Data(contentsOf: cacheFile)
            guard let parsed = Self.parse(data),
                  let modified = attributes[.modificationDate] as? Date
            else {
                IOSSimulatorLog.runtime.debug("The cached simulator index is unreadable; refetching.")
                return nil
            }
            return Cached(parsed: parsed, modified: modified)
        } catch {
            IOSSimulatorLog.runtime.debug("The cached simulator index could not be read: \(error: error)")
            return nil
        }
    }

    private func write(_ data: Data) {
        do {
            try FileManager.default.createDirectory(
                at: cacheFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: cacheFile, options: .atomic)
        } catch {
            IOSSimulatorLog.runtime.debug("The simulator index cache could not be written: \(error: error)")
        }
    }
}
