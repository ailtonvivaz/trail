import Foundation
import Testing
@testable import TrailClient

@Suite("Location places composition")
struct LocationPlacesCompositionTests {
    @Test("Saving an existing place keeps its creation time; a new one starts now")
    func placeKeepsCreationTime() throws {
        let id = UUID()
        let created = Date(timeIntervalSince1970: 1_000)
        let now = Date(timeIntervalSince1970: 2_000)
        let snapshot = LocationPlacesSnapshot(
            places: [
                SavedLocationPlace(
                    id: id,
                    name: "Old",
                    coordinates: try LocationCoordinates(latitude: 1, longitude: 2),
                    createdAt: created,
                    updatedAt: created
                )
            ],
            metadata: .init(protocolVersion: .current, correlationID: "places")
        )
        let coordinates = try LocationCoordinates(latitude: 3, longitude: 4)

        let updated = snapshot.savingPlace(id: id, name: "New", coordinates: coordinates, now: now)
        let added = snapshot.savingPlace(id: UUID(), name: "Other", coordinates: coordinates, now: now)

        #expect(updated.createdAt == created)
        #expect(updated.updatedAt == now)
        #expect(updated.name == "New")
        #expect(added.createdAt == now)
        #expect(added.updatedAt == now)
    }
}
