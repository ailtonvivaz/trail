import Foundation
import Testing

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android device art store")
struct AndroidDeviceArtStoreTests {
    private static let back = Data("back-bytes".utf8)
    private static let layout = Data("parts {}".utf8)
    private static let manifest = AndroidDeviceArtManifest(
        commit: "abc123",
        devices: ["pixel_fold": [
            .init(path: "closed/layout", byteCount: layout.count, sha256: AndroidRunnerArtifactDigest.hexDigest(of: layout)),
            .init(path: "closed/back.webp", byteCount: back.count, sha256: AndroidRunnerArtifactDigest.hexDigest(of: back)),
        ]]
    )

    @Test("Downloads one device's files at the pinned commit into Trail's data folder, once")
    func downloadsOnce() async throws {
        let data = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: data) }
        let fetcher = StaticArtFetcher(files: ["closed/layout": Self.layout, "closed/back.webp": Self.back])
        let store = AndroidDeviceArtStore(dataDirectory: data, manifest: Self.manifest, fetcher: fetcher)

        #expect(store.downloadedDirectory(for: "pixel_fold") == nil)
        async let first = store.ensure("pixel_fold")
        async let second = store.ensure("pixel_fold")
        let directories = await [first, second]
        let directory = try #require(directories[0])
        #expect(directories[1] == directory)
        #expect(directory.path.hasSuffix("device-art/abc123/pixel_fold"))
        #expect(try Data(contentsOf: directory.appendingPathComponent("closed/back.webp")) == Self.back)
        #expect(await fetcher.requested.count == 2)
        #expect(await fetcher.requested.allSatisfy { $0.absoluteString.contains("/+/abc123/artwork/resources/device-art-resources/pixel_fold/") && $0.absoluteString.hasSuffix("?format=TEXT") })

        #expect(await store.ensure("pixel_fold") == directory)
        #expect(await fetcher.requested.count == 2)
    }

    @Test("A file whose hash differs is refused: nothing kept, and no retry until the delay passes")
    func refusesMismatch() async throws {
        let data = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: data) }
        let fetcher = StaticArtFetcher(files: ["closed/layout": Self.layout, "closed/back.webp": Data("tampered!!".utf8)])
        let store = AndroidDeviceArtStore(dataDirectory: data, manifest: Self.manifest, fetcher: fetcher)

        #expect(await store.ensure("pixel_fold") == nil)
        #expect(store.downloadedDirectory(for: "pixel_fold") == nil)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.root.path)
        #expect(leftovers.isEmpty)
        let attempts = await fetcher.requested.count
        #expect(await store.ensure("pixel_fold") == nil)
        #expect(await fetcher.requested.count == attempts)
        // An explicit repair tries again at once.
        #expect(await store.ensure("pixel_fold", ignoringRecentFailure: true) == nil)
        #expect(await fetcher.requested.count > attempts)
    }

    @Test("A device the manifest does not know never reaches the network")
    func unknownDevice() async {
        let fetcher = StaticArtFetcher(files: [:])
        let store = AndroidDeviceArtStore(dataDirectory: temporaryDirectory(), manifest: Self.manifest, fetcher: fetcher)
        #expect(await store.ensure("galaxy_s99") == nil)
        #expect(await fetcher.requested.isEmpty)
    }

    @Test("The pinned manifest covers the Pixel phones and foldables Trail meets")
    func pinnedManifest() throws {
        let pinned = AndroidDeviceArtManifest.pinned
        #expect(pinned.commit.count == 40)
        for model in ["pixel_8", "pixel_fold", "pixel_9_pro_fold"] {
            let files = try #require(pinned.devices[model])
            #expect(files.allSatisfy { $0.sha256.count == 64 && $0.byteCount > 0 })
        }
        #expect(pinned.devices["pixel_fold"]?.contains { $0.path == "closed/layout" } == true)
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("device-art-\(UUID().uuidString)", isDirectory: true)
    }
}

/// Answers each manifest path with fixed bytes and records what was asked.
actor StaticArtFetcher: AndroidDeviceArtFetching {
    private let files: [String: Data]
    private(set) var requested: [URL] = []

    init(files: [String: Data]) { self.files = files }

    func fetch(_ url: URL) async throws -> Data {
        requested.append(url)
        let path = url.path.components(separatedBy: "/device-art-resources/").last?
            .split(separator: "/", maxSplits: 1).last.map(String.init) ?? ""
        guard let data = files[path] else { throw AndroidDeviceArtError.httpStatus(404) }
        return data
    }
}
