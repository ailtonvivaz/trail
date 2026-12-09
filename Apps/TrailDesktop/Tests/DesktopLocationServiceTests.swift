import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Location models")
struct DesktopLocationServiceTests {
    @Test(
        "Every trip failure reason has its own catalog key",
        arguments: [
            (LocationTripFailureReason.noRoute, "location.trip.failure.no_route"),
            (.placeNotFound, "location.trip.failure.place_not_found"),
            (.originUnknown, "location.trip.failure.origin_unknown"),
            (.geoUnavailable, "location.trip.failure.geo_unavailable"),
            (.device, "location.trip.failure.device"),
        ]
    )
    func failureReasonKeys(reason: LocationTripFailureReason, key: String) {
        #expect(reason.message.key == key)
    }

    @Test("The applied location exposes its coordinates and place only when set")
    func appliedAccessors() throws {
        let coordinates = try LocationCoordinates(latitude: 51.5074, longitude: -0.1278)
        let place = try LocationPlace(name: "Westminster", coordinates: coordinates)
        let applied = DesktopLocationApplied.set(coordinates: coordinates, place: place, provenance: .trip)

        #expect(applied.coordinates == coordinates)
        #expect(applied.place == place)
        #expect(DesktopLocationApplied.unknown.coordinates == nil)
        #expect(DesktopLocationApplied.cleared.place == nil)
    }

    @Test("Travel modes name their symbol and picker keys")
    func travelModePresentation() {
        #expect(LocationTravelMode.walk.title.key == "location.mode.walk")
        #expect(LocationTravelMode.car.goTitle.key == "location.mode.go.car")
        #expect(LocationTravelMode.bike.symbolName == "bicycle")
    }
}
