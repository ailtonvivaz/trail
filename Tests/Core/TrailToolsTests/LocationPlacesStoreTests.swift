import Foundation
import Testing
@testable import TrailTools

@Suite("Location places store")
struct LocationPlacesStoreTests {
    @Test("Persists places atomically and reloads them")
    func persistsAndReloads() async throws {
        let fixture = try LocationPlacesFixture()
        let store = try LocationPlacesStore(fileURL: fixture.fileURL)
        let place = try fixture.place(name: "Office")

        try await store.upsert(place)

        let reloaded = try LocationPlacesStore(fileURL: fixture.fileURL)
        let snapshot = await reloaded.snapshot()
        #expect(snapshot.places == [place])
        try fixture.remove()
    }

    @Test("Saving or pinning from a stale copy keeps the use the daemon recorded")
    func upsertKeepsUseHistory() async throws {
        let fixture = try LocationPlacesFixture()
        let store = try LocationPlacesStore(fileURL: fixture.fileURL)
        let stale = try fixture.place(name: "Office")
        try await store.upsert(stale)
        let usedAt = Date(timeIntervalSince1970: 4_000_000_000)
        try await store.remember(
            LocationPlace(name: "Office", coordinates: stale.coordinates),
            at: usedAt
        )

        // The client pins from the copy it read before the use.
        let pinned = try stale.replacing(pinned: true, updatedAt: usedAt)
        try await store.upsert(pinned)

        let saved = try #require(await store.snapshot().places.first { $0.id == stale.id })
        #expect(saved.pinned)
        #expect(saved.lastUsedAt == usedAt)
        #expect(saved.createdAt == stale.createdAt)
        try fixture.remove()
    }

    @Test("Concurrent mutations retain every unique value")
    func serializesConcurrentMutations() async throws {
        let fixture = try LocationPlacesFixture()
        let store = try LocationPlacesStore(fileURL: fixture.fileURL)
        let places = try (0 ..< 40).map { try fixture.place(name: "Place \($0)", pinned: true) }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for place in places {
                group.addTask {
                    try await store.upsert(place)
                }
            }
            try await group.waitForAll()
        }

        #expect(await store.snapshot().places.count == places.count)
        let reloaded = try LocationPlacesStore(fileURL: fixture.fileURL)
        #expect(await reloaded.snapshot().places.count == places.count)
        try fixture.remove()
    }

    @Test("Rejects corrupt data without overwriting it")
    func rejectsCorruptData() throws {
        let fixture = try LocationPlacesFixture()
        let corrupt = Data("{\"schemaVersion\":99}".utf8)
        try corrupt.write(to: fixture.fileURL, options: .atomic)

        #expect(throws: LocationPlacesError.self) {
            _ = try LocationPlacesStore(fileURL: fixture.fileURL)
        }
        #expect(try Data(contentsOf: fixture.fileURL) == corrupt)
        try fixture.remove()
    }

    @Test("Canonical models trim names and reject invalid values")
    func validatesModels() throws {
        let fixture = try LocationPlacesFixture()
        let place = try fixture.place(name: "  Home  ")
        #expect(place.name == "Home")
        #expect(throws: LocationPlacesError.self) {
            _ = try SavedLocationPlace(name: "   ", coordinates: fixture.coordinate(latitude: 0, longitude: 0))
        }
        #expect(throws: (any Error).self) {
            _ = try fixture.coordinate(latitude: 91, longitude: 0)
        }
        try fixture.remove()
    }
}

private struct LocationPlacesFixture {
    let directoryURL: URL
    let fileURL: URL

    init() throws {
        directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-location-places-tests-\(UUID().uuidString)", isDirectory: true)
        fileURL = directoryURL.appendingPathComponent("locations.json")
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: false)
    }

    func coordinate(latitude: Double, longitude: Double) throws -> LocationCoordinates {
        try LocationCoordinates(latitude: latitude, longitude: longitude)
    }

    /// Whole-second dates: the store persists ISO 8601 without fractions, so a `Date()` default
    /// would not survive a reload. `pinned` keeps a place out of the recents pruning (30).
    func place(name: String, pinned: Bool = false) throws -> SavedLocationPlace {
        try SavedLocationPlace(
            name: name,
            coordinates: coordinate(latitude: -23.5505, longitude: -46.6333),
            pinned: pinned,
            lastUsedAt: Date(timeIntervalSince1970: 2),
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 2)
        )
    }

    func remove() throws {
        try FileManager.default.removeItem(at: directoryURL)
    }
}
