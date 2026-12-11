import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import TrailAndroidShared

/// A package revision as Google's repository XML spells it (`<major>/<minor>/<micro>/<preview>`).
/// A stable release (no `preview`) is newer than any preview of the same number.
package struct AndroidRepositoryRevision: Sendable, Equatable, Comparable, CustomStringConvertible {
    package var major: Int
    package var minor: Int
    package var micro: Int
    package var preview: Int?

    package init(major: Int, minor: Int = 0, micro: Int = 0, preview: Int? = nil) {
        self.major = major
        self.minor = minor
        self.micro = micro
        self.preview = preview
    }

    package static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.micro != rhs.micro { return lhs.micro < rhs.micro }
        switch (lhs.preview, rhs.preview) {
        case (nil, _): return false
        case (.some, nil): return true
        case (.some(let left), .some(let right)): return left < right
        }
    }

    package var description: String {
        let base = "\(major).\(minor).\(micro)"
        return preview.map { "\(base)-rc\($0)" } ?? base
    }
}

/// One downloadable `<archive>` of a package.
package struct AndroidRepositoryArchive: Sendable, Equatable {
    /// Absolute: resolved against the manifest's base URL.
    package var url: URL
    package var sizeBytes: Int64
    package var sha1: String
    /// `macosx`, `linux`, `windows`; nil when the archive is for every host.
    package var hostOS: String?
    /// `aarch64`, `x64`; nil when the archive is for every architecture.
    package var hostArch: String?

    package func matches(os: String, arch: String) -> Bool {
        (hostOS == nil || hostOS == os) && (hostArch == nil || hostArch == arch)
    }
}

package struct AndroidRepositoryDependency: Sendable, Equatable {
    package var path: String
    package var minRevision: AndroidRepositoryRevision?
}

package struct AndroidRepositoryPackage: Sendable, Equatable {
    package var path: String
    package var revision: AndroidRepositoryRevision
    /// `channel-0` is stable.
    package var channel: String
    package var licenseID: String?
    package var dependencies: [AndroidRepositoryDependency]
    package var archives: [AndroidRepositoryArchive]

    /// The archive for this host: the first whose host OS and architecture match or are absent.
    package func archive(os: String, arch: String) -> AndroidRepositoryArchive? {
        archives.first { $0.matches(os: os, arch: arch) }
    }
}

package struct AndroidRepositoryHost: Sendable, Equatable {
    package var os: String
    package var arch: String

    package init(os: String, arch: String) {
        self.os = os
        self.arch = arch
    }

    package static let appleSilicon = AndroidRepositoryHost(os: "macosx", arch: "aarch64")
    package static let linuxX64 = AndroidRepositoryHost(os: "linux", arch: "x64")

    /// The host Trail runs on, in the repository's terms (`host-os`, `host-arch`).
    package static let current: AndroidRepositoryHost = {
        #if os(macOS)
            let os = "macosx"
        #elseif os(Windows)
            let os = "windows"
        #else
            let os = "linux"
        #endif
        #if arch(arm64)
            return AndroidRepositoryHost(os: os, arch: "aarch64")
        #else
            return AndroidRepositoryHost(os: os, arch: "x64")
        #endif
    }()

    /// The system image ABI that runs natively (hardware-accelerated) on this host's CPU.
    package var systemImageABI: String { arch == "aarch64" ? "arm64-v8a" : "x86_64" }
}

package enum AndroidRepositoryManifestError: Error, Equatable {
    case malformedXML(String)
    case noCachedManifest(String)
}

/// The packages and license texts of one or more repository XMLs (`repository2-3.xml`,
/// `sys-img/google_apis/sys-img2-3.xml`). Pure data: parsing never touches the network.
package struct AndroidRepositoryManifest: Sendable, Equatable {
    package static let repositoryBaseURL = URL(string: "https://dl.google.com/android/repository/")!
    package static let googleAPIsSystemImagesBaseURL =
        URL(string: "https://dl.google.com/android/repository/sys-img/google_apis/")!
    package static let stableChannel = "channel-0"

    package var packages: [AndroidRepositoryPackage]
    /// License text by `<license id>`.
    package var licenses: [String: String]

    package init(packages: [AndroidRepositoryPackage] = [], licenses: [String: String] = [:]) {
        self.packages = packages
        self.licenses = licenses
    }

    package static func parse(data: Data, baseURL: URL) throws -> AndroidRepositoryManifest {
        let builder = ManifestXMLBuilder(baseURL: baseURL)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = builder
        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription ?? "unknown XML error"
            AndroidLog.device.debug(
                "Android repository manifest rejected line=\(parser.lineNumber, privacy: .public) reason=\(reason, privacy: .private)"
            )
            throw AndroidRepositoryManifestError.malformedXML(reason)
        }
        guard builder.isComplete else {
            AndroidLog.device.debug("Android repository manifest rejected: the document ended before its elements closed")
            throw AndroidRepositoryManifestError.malformedXML("the document ended before its elements closed")
        }
        return AndroidRepositoryManifest(packages: builder.packages, licenses: builder.licenses)
    }

    /// This manifest plus another (the sets are disjoint in practice; the other's license wins on a clash).
    package func merging(_ other: AndroidRepositoryManifest) -> AndroidRepositoryManifest {
        AndroidRepositoryManifest(
            packages: packages + other.packages,
            licenses: licenses.merging(other.licenses) { _, new in new }
        )
    }

    /// The newest stable (`channel-0`) release of `path` that has an archive for `host`.
    package func latest(
        path: String,
        host: AndroidRepositoryHost = .current
    ) -> AndroidRepositoryPackage? {
        packages
            .filter {
                $0.path == path && $0.channel == Self.stableChannel
                    && $0.archive(os: host.os, arch: host.arch) != nil
            }
            .max { $0.revision < $1.revision }
    }

    package func licenseText(for pkg: AndroidRepositoryPackage) -> String? {
        pkg.licenseID.flatMap { licenses[$0] }
    }
}

private final class ManifestXMLBuilder: NSObject, XMLParserDelegate {
    private(set) var packages: [AndroidRepositoryPackage] = []
    private(set) var licenses: [String: String] = [:]

    private let baseURL: URL
    private var stack: [String] = []
    private var text = ""
    private var sawElement = false

    /// Every element the document opened was closed. Linux's XMLParser reports success for a
    /// document cut short (a download that ended early); its open elements give it away.
    var isComplete: Bool { sawElement && stack.isEmpty }

    private var licenseID: String?
    private var pkg: PackageDraft?
    private var dependency: DependencyDraft?
    private var archive: ArchiveDraft?
    private var checksumType: String?

    init(baseURL: URL) {
        self.baseURL = baseURL
    }

    private struct PackageDraft {
        var path: String
        var revision = AndroidRepositoryRevision(major: 0)
        var channel = ""
        var licenseID: String?
        var dependencies: [AndroidRepositoryDependency] = []
        var archives: [AndroidRepositoryArchive] = []
    }

    private struct DependencyDraft {
        var path: String
        var minRevision: AndroidRepositoryRevision?
    }

    private struct ArchiveDraft {
        var url: String?
        var size: Int64?
        var sha1: String?
        var hostOS: String?
        var hostArch: String?
    }

    private static func localName(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        let name = Self.localName(elementName)
        sawElement = true
        stack.append(name)
        text = ""
        switch name {
        case "license" where pkg == nil:
            licenseID = attributeDict["id"]
        case "remotePackage":
            pkg = PackageDraft(path: attributeDict["path"] ?? "")
        case "uses-license":
            pkg?.licenseID = attributeDict["ref"]
        case "channelRef":
            pkg?.channel = attributeDict["ref"] ?? ""
        case "dependency":
            dependency = DependencyDraft(path: attributeDict["path"] ?? "")
        case "min-revision":
            dependency?.minRevision = AndroidRepositoryRevision(major: 0)
        case "archive":
            archive = ArchiveDraft()
        case "checksum":
            checksumType = attributeDict["type"]
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text += String(decoding: CDATABlock, as: UTF8.self)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = Self.localName(elementName)
        defer {
            stack.removeLast()
            text = ""
        }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "license" where pkg == nil:
            if let id = licenseID { licenses[id] = value }
            licenseID = nil
        case "major", "minor", "micro", "preview":
            applyRevisionComponent(name, value)
        case "size":
            if archive != nil { archive?.size = Int64(value) }
        case "checksum":
            if archive != nil, archive?.sha1 == nil, !value.isEmpty, checksumType == nil || checksumType == "sha1" { archive?.sha1 = value.lowercased() }
        case "url":
            if archive != nil { archive?.url = value }
        case "host-os":
            archive?.hostOS = value
        case "host-arch":
            archive?.hostArch = value
        case "archive":
            finishArchive()
        case "dependency":
            if let draft = dependency {
                pkg?.dependencies.append(
                    AndroidRepositoryDependency(path: draft.path, minRevision: draft.minRevision)
                )
            }
            dependency = nil
        case "remotePackage":
            if let draft = pkg, !draft.path.isEmpty {
                packages.append(
                    AndroidRepositoryPackage(
                        path: draft.path,
                        revision: draft.revision,
                        channel: draft.channel,
                        licenseID: draft.licenseID,
                        dependencies: draft.dependencies,
                        archives: draft.archives
                    )
                )
            }
            pkg = nil
        default:
            break
        }
    }

    private func applyRevisionComponent(_ name: String, _ value: String) {
        guard let number = Int(value) else { return }
        // `<revision>` of the package, or the `<min-revision>` of its current dependency.
        let parent = stack.dropLast().last
        func apply(_ revision: inout AndroidRepositoryRevision) {
            switch name {
            case "major": revision.major = number
            case "minor": revision.minor = number
            case "micro": revision.micro = number
            default: revision.preview = number
            }
        }
        if parent == "min-revision", dependency != nil {
            if dependency?.minRevision != nil { apply(&dependency!.minRevision!) }
        } else if parent == "revision", pkg != nil, dependency == nil {
            apply(&pkg!.revision)
        }
    }

    private func finishArchive() {
        defer { archive = nil }
        guard let draft = archive, let rawURL = draft.url, let size = draft.size, let sha1 = draft.sha1,
              let url = URL(string: rawURL, relativeTo: baseURL)?.absoluteURL
        else {
            AndroidLog.device.debug(
                "Android repository archive skipped (incomplete) package=\(pkg?.path ?? "?", privacy: .private)"
            )
            return
        }
        pkg?.archives.append(
            AndroidRepositoryArchive(
                url: url,
                sizeBytes: size,
                sha1: sha1,
                hostOS: draft.hostOS,
                hostArch: draft.hostArch
            )
        )
    }
}

/// Where a repository XML lives and what it is cached as.
package struct AndroidRepositorySource: Sendable, Equatable {
    package var cacheFileName: String
    package var url: URL
    /// What relative archive URLs in this XML resolve against.
    package var baseURL: URL

    package static let repository = AndroidRepositorySource(
        cacheFileName: "repository2-3.xml",
        url: AndroidRepositoryManifest.repositoryBaseURL.appendingPathComponent("repository2-3.xml"),
        baseURL: AndroidRepositoryManifest.repositoryBaseURL
    )
    package static let googleAPIsSystemImages = AndroidRepositorySource(
        cacheFileName: "sys-img2-3-google_apis.xml",
        url: AndroidRepositoryManifest.googleAPIsSystemImagesBaseURL.appendingPathComponent("sys-img2-3.xml"),
        baseURL: AndroidRepositoryManifest.googleAPIsSystemImagesBaseURL
    )
}

/// The raw repository XMLs kept under `TRAIL_HOME/cache/android-repository/`, refreshed at most
/// once a day (conditional on `If-Modified-Since`) unless forced. The network is injected.
package struct AndroidRepositoryManifestCache: Sendable {
    /// Fetches `url`; `ifModifiedSince` is the `Last-Modified` of the copy on disk. Returns nil data
    /// when the server says "not modified", else the body and its `Last-Modified`.
    package typealias Fetch = @Sendable (_ url: URL, _ ifModifiedSince: Date?) async throws -> (data: Data?, lastModified: Date?)

    package static let refreshInterval: TimeInterval = 24 * 60 * 60
    /// After a failed refresh with a stale copy on disk, how long before the fetch is tried again
    /// (each detection would otherwise wait on two network timeouts).
    package static let failedRefreshRetryInterval: TimeInterval = 120

    private let directory: URL
    private let fetch: Fetch
    private let now: @Sendable () -> Date

    package init(directory: URL, fetch: @escaping Fetch, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.fetch = fetch
        self.now = now
    }

    private struct Metadata: Codable {
        var checkedAt: Date
        var lastModified: Date?
        /// When the last refresh failed with a stale copy to fall back on.
        var failedAt: Date?
    }

    /// Both XMLs parsed and merged.
    package func loadManifest(force: Bool = false) async throws -> AndroidRepositoryManifest {
        var merged = AndroidRepositoryManifest()
        for source in [AndroidRepositorySource.repository, .googleAPIsSystemImages] {
            let data = try await load(source, force: force)
            merged = merged.merging(try AndroidRepositoryManifest.parse(data: data, baseURL: source.baseURL))
        }
        return merged
    }

    /// The XML bytes for `source`: the cached copy when it was checked less than a day ago, else
    /// a (conditional) fetch. A failed fetch falls back to the cached copy; without one it throws.
    package func load(_ source: AndroidRepositorySource, force: Bool = false) async throws -> Data {
        let cached = readCached(source)
        if !force, let cached, now().timeIntervalSince(cached.meta.checkedAt) < Self.refreshInterval {
            return cached.data
        }
        if !force, let cached, let failedAt = cached.meta.failedAt,
            now().timeIntervalSince(failedAt) < Self.failedRefreshRetryInterval
        {
            return cached.data
        }
        let result: (data: Data?, lastModified: Date?)
        do {
            result = try await fetch(source.url, cached?.meta.lastModified)
        } catch {
            guard let cached else { throw error }
            var meta = cached.meta
            meta.failedAt = now()
            store(source, data: nil, meta: meta)
            AndroidLog.device.debug(
                "Android repository refresh failed, using the cached copy file=\(source.cacheFileName, privacy: .private) \(error: error)"
            )
            return cached.data
        }
        if let data = result.data {
            store(source, data: data, meta: Metadata(checkedAt: now(), lastModified: result.lastModified))
            return data
        }
        guard let cached else {
            throw AndroidRepositoryManifestError.noCachedManifest(source.cacheFileName)
        }
        store(
            source,
            data: nil,
            meta: Metadata(checkedAt: now(), lastModified: result.lastModified ?? cached.meta.lastModified)
        )
        return cached.data
    }

    private func dataURL(_ source: AndroidRepositorySource) -> URL {
        directory.appendingPathComponent(source.cacheFileName, isDirectory: false)
    }

    private func metaURL(_ source: AndroidRepositorySource) -> URL {
        directory.appendingPathComponent(source.cacheFileName + ".meta.json", isDirectory: false)
    }

    private func readCached(_ source: AndroidRepositorySource) -> (data: Data, meta: Metadata)? {
        guard FileManager.default.fileExists(atPath: dataURL(source).path) else { return nil }
        do {
            let data = try Data(contentsOf: dataURL(source))
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let meta: Metadata
            if FileManager.default.fileExists(atPath: metaURL(source).path) {
                meta = try decoder.decode(Metadata.self, from: try Data(contentsOf: metaURL(source)))
            } else {
                // Data without metadata: usable, but due for a refresh.
                meta = Metadata(checkedAt: .distantPast, lastModified: nil)
            }
            return (data, meta)
        } catch {
            AndroidLog.device.debug(
                "Android repository cache unreadable, refetching file=\(source.cacheFileName, privacy: .private) \(error: error)"
            )
            return nil
        }
    }

    /// Best effort: a copy that cannot be written is only a missed cache hit.
    private func store(_ source: AndroidRepositorySource, data: Data?, meta: Metadata) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let data { try data.write(to: dataURL(source), options: .atomic) }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(meta).write(to: metaURL(source), options: .atomic)
        } catch {
            AndroidLog.device.debug(
                "Android repository cache not written file=\(source.cacheFileName, privacy: .private) \(error: error)"
            )
        }
    }
}
