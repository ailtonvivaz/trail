import Foundation
import Testing
import TrailTools

@testable import TrailDaemon

@Suite("Network body store")
struct NetworkBodyStoreTests {
    @Test("stores a bounded prefix with complete typed metadata")
    func truncatesAndPreservesMetadata() async throws {
        let directory = try makeNetworkBodyTestDirectory()
        defer { removeNetworkBodyTestDirectory(directory) }
        let store = NetworkBodyStore(
            directory: directory,
            limits: try NetworkBodyStoreLimits(
                maximumCapturedBytesPerBody: 4,
                maximumStoredBytes: 16,
                maximumEntryCount: 4
            )
        )

        let reference = try await store.store(
            Data("abcdefgh".utf8),
            mediaType: "text/plain",
            charset: "utf-8",
            contentEncoding: "gzip",
            filename: "sample.txt"
        )

        #expect(reference.sha256 == "88d4266fd4e6338d13b845fcf289579d209c897823b9217da3e161936f031589")
        #expect(reference.byteCount == 8)
        #expect(reference.capturedCount == 4)
        #expect(reference.mediaType == "text/plain")
        #expect(reference.charset == "utf-8")
        #expect(reference.contentEncoding == "gzip")
        #expect(reference.filename == "sample.txt")
        #expect(reference.truncated)
        #expect(try await store.read(reference) == Data("abcd".utf8))
    }

    @Test("an observed complete size may exceed an already bounded supplied prefix")
    func storesPreboundedTraffic() async throws {
        let directory = try makeNetworkBodyTestDirectory()
        defer { removeNetworkBodyTestDirectory(directory) }
        let store = NetworkBodyStore(
            directory: directory,
            limits: try NetworkBodyStoreLimits(
                maximumCapturedBytesPerBody: 8,
                maximumStoredBytes: 16,
                maximumEntryCount: 4
            )
        )

        let reference = try await store.store(Data("prefix".utf8), byteCount: 800)

        #expect(reference.byteCount == 800)
        #expect(reference.capturedCount == 6)
        #expect(reference.truncated)
        #expect(try await store.read(reference) == Data("prefix".utf8))
    }

    @Test("concurrent equal bodies coalesce into one content-addressed entry")
    func concurrentStoresCoalesce() async throws {
        let directory = try makeNetworkBodyTestDirectory()
        defer { removeNetworkBodyTestDirectory(directory) }
        let store = NetworkBodyStore(
            directory: directory,
            limits: try NetworkBodyStoreLimits(
                maximumCapturedBytesPerBody: 1_024,
                maximumStoredBytes: 8_192,
                maximumEntryCount: 64
            )
        )
        let body = Data(repeating: 0x5a, count: 512)

        let references = try await withThrowingTaskGroup(
            of: NetworkBodyReference.self,
            returning: [NetworkBodyReference].self
        ) { group in
            for _ in 0 ..< 32 {
                group.addTask { try await store.store(body, mediaType: "application/octet-stream") }
            }
            var values: [NetworkBodyReference] = []
            for try await value in group { values.append(value) }
            return values
        }

        #expect(Set(references.map(\.sha256)).count == 1)
        let statistics = try await store.statistics()
        #expect(statistics.entryCount == 1)
        #expect(statistics.storedByteCount == body.count)
        #expect(try await store.read(references[0]) == body)
    }

    @Test("body corruption is detected by size and digest")
    func detectsCorruption() async throws {
        let directory = try makeNetworkBodyTestDirectory()
        defer { removeNetworkBodyTestDirectory(directory) }
        let store = NetworkBodyStore(directory: directory)
        let reference = try await store.store(Data("original".utf8))
        let url = directory
            .appendingPathComponent(reference.sha256)
            .appendingPathExtension("body")
        try Data("corrupt".utf8).write(to: url, options: .atomic)

        do {
            _ = try await store.read(reference)
            Issue.record("Expected corruption to be detected")
        } catch let error as NetworkBodyStoreError {
            guard case let .corruptBody(sha256, expected, actual, actualSHA256) = error else {
                Issue.record("Unexpected store error: \(error)")
                return
            }
            #expect(sha256 == reference.sha256)
            #expect(expected == reference.capturedCount)
            #expect(actual == 7)
            #expect(actualSHA256 != reference.sha256)
        }
    }

    @Test("FIFO eviction is stable across store restart")
    func deterministicEvictionPersists() async throws {
        let directory = try makeNetworkBodyTestDirectory()
        defer { removeNetworkBodyTestDirectory(directory) }
        let limits = try NetworkBodyStoreLimits(
            maximumCapturedBytesPerBody: 4,
            maximumStoredBytes: 8,
            maximumEntryCount: 2
        )
        let firstStore = NetworkBodyStore(directory: directory, limits: limits)
        let first = try await firstStore.store(Data("aaaa".utf8))
        let second = try await firstStore.store(Data("bbbb".utf8))
        let third = try await firstStore.store(Data("cccc".utf8))

        let firstStatistics = try await firstStore.statistics()
        #expect(firstStatistics.sha256InEvictionOrder == [second.sha256, third.sha256])
        await expectMissing(first, from: firstStore)
        #expect(try await firstStore.read(second) == Data("bbbb".utf8))
        #expect(try await firstStore.read(third) == Data("cccc".utf8))

        let restartedStore = NetworkBodyStore(directory: directory, limits: limits)
        let restartedStatistics = try await restartedStore.statistics()
        #expect(restartedStatistics == firstStatistics)
        await expectMissing(first, from: restartedStore)
        #expect(try await restartedStore.read(second) == Data("bbbb".utf8))
        #expect(try await restartedStore.read(third) == Data("cccc".utf8))
    }

    @Test("storage bytes independently evict the oldest body")
    func storageLimitEvictsOldest() async throws {
        let directory = try makeNetworkBodyTestDirectory()
        defer { removeNetworkBodyTestDirectory(directory) }
        let store = NetworkBodyStore(
            directory: directory,
            limits: try NetworkBodyStoreLimits(
                maximumCapturedBytesPerBody: 5,
                maximumStoredBytes: 6,
                maximumEntryCount: 10
            )
        )
        let first = try await store.store(Data("11111".utf8))
        let second = try await store.store(Data("22".utf8))

        await expectMissing(first, from: store)
        #expect(try await store.read(second) == Data("22".utf8))
        #expect(try await store.statistics().storedByteCount == 2)
    }

    @Test("a corrupt persistent index fails with a typed error")
    func corruptIndexIsTyped() async throws {
        let directory = try makeNetworkBodyTestDirectory()
        defer { removeNetworkBodyTestDirectory(directory) }
        try Data("not-json".utf8).write(
            to: directory.appendingPathComponent("index.json"),
            options: .atomic
        )
        let store = NetworkBodyStore(directory: directory)

        do {
            _ = try await store.statistics()
            Issue.record("Expected the corrupt index to fail")
        } catch let error as NetworkBodyStoreError {
            guard case .corruptIndex = error else {
                Issue.record("Unexpected store error: \(error)")
                return
            }
        }
    }

    @Test("declared byte count cannot be smaller than supplied bytes")
    func rejectsInvalidDeclaredCount() async throws {
        let directory = try makeNetworkBodyTestDirectory()
        defer { removeNetworkBodyTestDirectory(directory) }
        let store = NetworkBodyStore(directory: directory)

        await #expect(throws: NetworkBodyStoreError.self) {
            try await store.store(Data("four".utf8), byteCount: 3)
        }
    }
}

private func expectMissing(_ reference: NetworkBodyReference, from store: NetworkBodyStore) async {
    do {
        _ = try await store.read(reference)
        Issue.record("Expected \(reference.sha256) to be evicted")
    } catch let error as NetworkBodyStoreError {
        #expect(error == .missingBody(sha256: reference.sha256))
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

private func makeNetworkBodyTestDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("trail-network-body-tests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func removeNetworkBodyTestDirectory(_ url: URL) {
    do {
        try FileManager.default.removeItem(at: url)
    } catch {
        Issue.record("Failed to remove test directory \(url.path): \(error)")
    }
}
