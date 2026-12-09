import Foundation
import TrailClient

extension LocationTravelMode: @retroactive Identifiable {
    public var id: String { rawValue }
}

extension LocationTravelMode {
    /// The mode's name: the picker row.
    var title: LocalizedStringResource {
        switch self {
        case .walk: "location.mode.walk"
        case .run: "location.mode.run"
        case .bike: "location.mode.bike"
        case .car: "location.mode.car"
        }
    }

    /// The combo's label: says how the device will travel ("Go by Car").
    var goTitle: LocalizedStringResource {
        switch self {
        case .walk: "location.mode.go.walk"
        case .run: "location.mode.go.run"
        case .bike: "location.mode.go.bike"
        case .car: "location.mode.go.car"
        }
    }

    var symbolName: String {
        switch self {
        case .walk: "figure.walk"
        case .run: "figure.run"
        case .bike: "bicycle"
        case .car: "car"
        }
    }
}

extension LocationTripFailureReason {
    /// What the strip says when the trip could not start or went on.
    var message: LocalizedStringResource {
        switch self {
        case .noRoute: "location.trip.failure.no_route"
        case .placeNotFound: "location.trip.failure.place_not_found"
        case .originUnknown: "location.trip.failure.origin_unknown"
        case .geoUnavailable: "location.trip.failure.geo_unavailable"
        case .device: "location.trip.failure.device"
        }
    }
}
