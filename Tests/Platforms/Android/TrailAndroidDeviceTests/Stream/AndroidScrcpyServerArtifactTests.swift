import Foundation
import Testing

@testable import TrailAndroidDevice

@Suite("Android scrcpy server artifact")
struct AndroidScrcpyServerArtifactTests {
    @Test("Verified download is admitted atomically and then reused")
    func verifiedCacheAdmission() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-scrcpy-artifact-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let fetcher = ScrcpyArtifactFetcher(payload: Data("jar".utf8))
        let descriptor = AndroidScrcpyServerDescriptor(
            version: "test",
            sourceURL: URL(string: "https://example.invalid/server")!,
            sha256: "0163f1eea7894350060624d315234d40c508ab251ba121714e234503045faadd"
        )
        let store = AndroidScrcpyServerArtifactStore(descriptor: descriptor, fetcher: fetcher)

        let first = try await store.materialize(cacheDirectory: root)
        let second = try await store.materialize(cacheDirectory: root)

        #expect(first == second)
        #expect(try Data(contentsOf: first.fileURL) == Data("jar".utf8))
        #expect(await fetcher.fetchCount == 1)
    }

    @Test("Checksum mismatch is never admitted")
    func rejectsMismatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-scrcpy-artifact-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AndroidScrcpyServerArtifactStore(
            fetcher: ScrcpyArtifactFetcher(payload: Data("wrong".utf8))
        )
        await #expect(throws: AndroidScrcpyServerArtifactError.self) {
            _ = try await store.materialize(cacheDirectory: root)
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(AndroidScrcpyServerDescriptor.pinned.fileName).path))
    }

    @Test("Streaming accumulation rejects the chunk that crosses the cap")
    func streamingCap() throws {
        var accumulator = AndroidScrcpyDownloadAccumulator(maximumBytes: 5)
        try accumulator.append(Data([1, 2, 3]))

        #expect(throws: AndroidScrcpyServerArtifactError.self) {
            try accumulator.append(Data([4, 5, 6]))
        }
        #expect(try accumulator.completedData() == Data([1, 2, 3]))
    }
}

private actor ScrcpyArtifactFetcher: AndroidScrcpyServerFetching {
    let payload: Data
    private(set) var fetchCount = 0

    init(payload: Data) {
        self.payload = payload
    }

    func fetch(from _: URL, maximumBytes _: Int) async throws -> Data {
        fetchCount += 1
        return payload
    }
}
