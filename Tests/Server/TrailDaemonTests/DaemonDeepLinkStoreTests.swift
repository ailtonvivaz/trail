import Foundation
import Testing

@testable import TrailDaemon
@testable import TrailRuntime

@Suite("Daemon deep-link store")
struct DaemonDeepLinkStoreTests {
    @Test("persists newest-first and defaults an empty name to the URL")
    func savesNewestFirst() async throws {
        let directory = try makeDeepLinkTestDirectory()
        defer { removeDeepLinkTestDirectory(directory) }
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let store = try DaemonDeepLinkStore(dataDirectory: directory, now: { timestamp })

        let first = try await store.save(
            applicationID: "dev.trail.Sample",
            url: #require(URL(string: "sample://first")),
            name: "First"
        )
        let second = try await store.save(
            applicationID: "dev.trail.Sample",
            url: #require(URL(string: "sample://second")),
            name: "   "
        )
        let third = try await store.save(
            applicationID: "dev.trail.Sample",
            url: #require(URL(string: "sample://third"))
        )

        let collection = try await store.list(applicationID: "dev.trail.Sample")
        #expect(collection.links.map(\.id) == [third.id, second.id, first.id])
        #expect(collection.links[1].name == "sample://second")
        #expect(collection.links[2].name == "First")
        #expect(collection.links.allSatisfy { $0.createdAt == timestamp })
        #expect(collection.links.allSatisfy { isSafeDeepLinkID($0.id) })

        let restarted = try DaemonDeepLinkStore(dataDirectory: directory)
        #expect(try await restarted.list(applicationID: "dev.trail.Sample") == collection)
    }

    @Test("isolates applications and hashes their names away from filesystem paths")
    func applicationIsolation() async throws {
        let directory = try makeDeepLinkTestDirectory()
        defer { removeDeepLinkTestDirectory(directory) }
        let store = try DaemonDeepLinkStore(dataDirectory: directory)
        let firstApplication = "dev.trail/../../One"
        let secondApplication = "dev.trail.Two"

        _ = try await store.save(
            applicationID: firstApplication,
            url: #require(URL(string: "one://home"))
        )
        _ = try await store.save(
            applicationID: secondApplication,
            url: #require(URL(string: "two://home"))
        )

        #expect(try await store.list(applicationID: firstApplication).links.count == 1)
        #expect(try await store.list(applicationID: secondApplication).links.count == 1)
        let files = try persistedDeepLinkFiles(in: directory)
        #expect(files.count == 2)
        #expect(files.allSatisfy { $0.lastPathComponent.hasPrefix("app-") })
        #expect(files.allSatisfy { $0.deletingLastPathComponent().lastPathComponent == "v1" })
    }

    @Test("concurrent saves retain every update")
    func concurrentSaves() async throws {
        let directory = try makeDeepLinkTestDirectory()
        defer { removeDeepLinkTestDirectory(directory) }
        let store = try DaemonDeepLinkStore(
            dataDirectory: directory,
            limits: DaemonDeepLinkStoreLimits(
                maximumLinksPerApplication: 128,
                maximumDocumentByteCount: 512 * 1_024
            )
        )
        let urls = try (0 ..< 100).map { index in
            try #require(URL(string: "sample://item/\(index)"))
        }

        let saved = try await withThrowingTaskGroup(
            of: SavedDeepLink.self,
            returning: [SavedDeepLink].self
        ) { group in
            for url in urls {
                group.addTask {
                    try await store.save(
                        applicationID: "dev.trail.Concurrent",
                        url: url
                    )
                }
            }
            var links: [SavedDeepLink] = []
            for try await link in group { links.append(link) }
            return links
        }

        let collection = try await store.list(applicationID: "dev.trail.Concurrent")
        #expect(collection.links.count == 100)
        #expect(Set(collection.links.map(\.id)).count == 100)
        #expect(Set(collection.links.map(\.url)) == Set(saved.map(\.url)))

        let restarted = try DaemonDeepLinkStore(dataDirectory: directory)
        #expect(try await restarted.list(applicationID: "dev.trail.Concurrent").links.count == 100)
    }

    @Test("delete is scoped, idempotent for missing IDs, and durable")
    func deletesDurably() async throws {
        let directory = try makeDeepLinkTestDirectory()
        defer { removeDeepLinkTestDirectory(directory) }
        let store = try DaemonDeepLinkStore(dataDirectory: directory)
        let link = try await store.save(
            applicationID: "dev.trail.Sample",
            url: #require(URL(string: "sample://delete-me"))
        )

        #expect(try await store.delete(applicationID: "dev.trail.Other", id: link.id) == false)
        #expect(try await store.delete(applicationID: "dev.trail.Sample", id: link.id))
        #expect(try await store.delete(applicationID: "dev.trail.Sample", id: link.id) == false)
        #expect(try await store.list(applicationID: "dev.trail.Sample").links.isEmpty)

        let restarted = try DaemonDeepLinkStore(dataDirectory: directory)
        #expect(try await restarted.list(applicationID: "dev.trail.Sample").links.isEmpty)
    }

    @Test("rejects relative URLs and unsafe delete identifiers")
    func validatesInputs() async throws {
        let directory = try makeDeepLinkTestDirectory()
        defer { removeDeepLinkTestDirectory(directory) }
        let store = try DaemonDeepLinkStore(dataDirectory: directory)

        await #expect(throws: TrailError.self) {
            try await store.save(
                applicationID: "dev.trail.Sample",
                url: #require(URL(string: "relative/path"))
            )
        }
        await #expect(throws: DaemonDeepLinkStoreError.invalidIdentifier) {
            try await store.delete(applicationID: "dev.trail.Sample", id: "../unsafe")
        }
    }

    @Test("enforces collection and document limits without publishing failed state")
    func enforcesLimits() async throws {
        let collectionDirectory = try makeDeepLinkTestDirectory()
        defer { removeDeepLinkTestDirectory(collectionDirectory) }
        let collectionStore = try DaemonDeepLinkStore(
            dataDirectory: collectionDirectory,
            limits: DaemonDeepLinkStoreLimits(
                maximumLinksPerApplication: 1,
                maximumDocumentByteCount: 16 * 1_024
            )
        )
        _ = try await collectionStore.save(
            applicationID: "dev.trail.Sample",
            url: #require(URL(string: "sample://first"))
        )
        await #expect(throws: DaemonDeepLinkStoreError.self) {
            try await collectionStore.save(
                applicationID: "dev.trail.Sample",
                url: #require(URL(string: "sample://second"))
            )
        }
        #expect(try await collectionStore.list(applicationID: "dev.trail.Sample").links.count == 1)

        let documentDirectory = try makeDeepLinkTestDirectory()
        defer { removeDeepLinkTestDirectory(documentDirectory) }
        let documentStore = try DaemonDeepLinkStore(
            dataDirectory: documentDirectory,
            limits: DaemonDeepLinkStoreLimits(
                maximumLinksPerApplication: 10,
                maximumDocumentByteCount: 64
            )
        )
        await #expect(throws: DaemonDeepLinkStoreError.self) {
            try await documentStore.save(
                applicationID: "dev.trail.Sample",
                url: #require(URL(string: "sample://will-not-fit"))
            )
        }
        #expect(try await documentStore.list(applicationID: "dev.trail.Sample").links.isEmpty)
    }

    @Test("reports corrupt persisted JSON as a contextual typed error")
    func corruptJSON() async throws {
        let directory = try makeDeepLinkTestDirectory()
        defer { removeDeepLinkTestDirectory(directory) }
        let store = try DaemonDeepLinkStore(dataDirectory: directory)
        _ = try await store.save(
            applicationID: "dev.trail.Sample",
            url: #require(URL(string: "sample://home"))
        )
        let file = try #require(persistedDeepLinkFiles(in: directory).first)
        try DaemonSecureFile.writeAtomically(Data("{not-json".utf8), to: file)

        let restarted = try DaemonDeepLinkStore(dataDirectory: directory)
        do {
            _ = try await restarted.list(applicationID: "dev.trail.Sample")
            Issue.record("Expected corrupt deep-link JSON to fail")
        } catch let error as DaemonDeepLinkStoreError {
            guard case let .corruptCollection(applicationID, path, reason) = error else {
                Issue.record("Unexpected store error: \(error)")
                return
            }
            #expect(applicationID == "dev.trail.Sample")
            #expect(
                URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                    == file.resolvingSymlinksInPath().path
            )
            #expect(reason.hasPrefix("decode:"))
        }
    }

    @Test("rejects a document whose embedded application namespace changed")
    func applicationIdentityMismatch() async throws {
        let directory = try makeDeepLinkTestDirectory()
        defer { removeDeepLinkTestDirectory(directory) }
        let store = try DaemonDeepLinkStore(dataDirectory: directory)
        _ = try await store.save(
            applicationID: "dev.trail.Original",
            url: #require(URL(string: "sample://home"))
        )
        let file = try #require(persistedDeepLinkFiles(in: directory).first)
        let original = try String(contentsOf: file, encoding: .utf8)
        let modified = original.replacingOccurrences(
            of: "dev.trail.Original",
            with: "dev.trail.Impostor"
        )
        #expect(modified != original)
        try DaemonSecureFile.writeAtomically(Data(modified.utf8), to: file)

        let restarted = try DaemonDeepLinkStore(dataDirectory: directory)
        do {
            _ = try await restarted.list(applicationID: "dev.trail.Original")
            Issue.record("Expected an application namespace mismatch")
        } catch let error as DaemonDeepLinkStoreError {
            guard case let .corruptCollection(applicationID, path, reason) = error else {
                Issue.record("Unexpected store error: \(error)")
                return
            }
            #expect(applicationID == "dev.trail.Original")
            #expect(
                URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                    == file.resolvingSymlinksInPath().path
            )
            #expect(reason == "application-identity-mismatch")
        }
    }

    @Test("atomic persistence leaves no temporary files")
    func atomicWrite() async throws {
        let directory = try makeDeepLinkTestDirectory()
        defer { removeDeepLinkTestDirectory(directory) }
        let store = try DaemonDeepLinkStore(dataDirectory: directory)
        _ = try await store.save(
            applicationID: "dev.trail.Sample",
            url: #require(URL(string: "sample://home"))
        )

        let versionDirectory = directory
            .appendingPathComponent("deep-links", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
        let children = try FileManager.default.contentsOfDirectory(
            at: versionDirectory,
            includingPropertiesForKeys: nil
        )
        #expect(children.count == 1)
        #expect(children[0].pathExtension == "json")
        #expect(!children[0].lastPathComponent.hasSuffix(".tmp"))
    }

    @Test("identifier collision fails deterministically without losing the first link")
    func identifierCollision() async throws {
        let directory = try makeDeepLinkTestDirectory()
        defer { removeDeepLinkTestDirectory(directory) }
        let fixedUUID = try #require(
            UUID(uuidString: "00000000-0000-0000-0000-000000000001")
        )
        let store = try DaemonDeepLinkStore(
            dataDirectory: directory,
            makeUUID: { fixedUUID }
        )
        _ = try await store.save(
            applicationID: "dev.trail.Sample",
            url: #require(URL(string: "sample://first"))
        )

        await #expect(throws: DaemonDeepLinkStoreError.identifierGenerationFailed) {
            try await store.save(
                applicationID: "dev.trail.Sample",
                url: #require(URL(string: "sample://second"))
            )
        }
        #expect(try await store.list(applicationID: "dev.trail.Sample").links.count == 1)
    }
}

private func isSafeDeepLinkID(_ value: String) -> Bool {
    value.hasPrefix("dl_")
        && value.utf8.count <= SavedDeepLinkLimits.maximumIDByteCount
        && value.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII
                && (CharacterSet.alphanumerics.contains(scalar)
                    || scalar == "_" || scalar == "-")
        }
}

private func persistedDeepLinkFiles(in dataDirectory: URL) throws -> [URL] {
    let directory = dataDirectory
        .appendingPathComponent("deep-links", isDirectory: true)
        .appendingPathComponent("v1", isDirectory: true)
    return try FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: nil
    ).filter { $0.pathExtension == "json" }
}

private func makeDeepLinkTestDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("trail-deep-link-tests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func removeDeepLinkTestDirectory(_ url: URL) {
    do {
        try FileManager.default.removeItem(at: url)
    } catch {
        Issue.record("Failed to remove deep-link test directory \(url.path): \(error)")
    }
}
