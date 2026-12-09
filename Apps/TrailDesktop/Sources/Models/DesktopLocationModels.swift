import Foundation
import TrailClient

enum DesktopLocationValidationError: Error, Hashable, Sendable {
    case missingLatitude
    case missingLongitude
    case malformedPair
    case invalidLatitude
    case invalidLongitude

    var technicalCode: String {
        switch self {
        case .missingLatitude: "location_missing_latitude"
        case .missingLongitude: "location_missing_longitude"
        case .malformedPair: "location_malformed_coordinate_pair"
        case .invalidLatitude: "location_invalid_latitude"
        case .invalidLongitude: "location_invalid_longitude"
        }
    }
}

struct DesktopLocationCoordinate: Hashable, Sendable {
    let latitude: Double
    let longitude: Double

    init(latitude: Double, longitude: Double) throws {
        guard latitude.isFinite, (-90.0 ... 90.0).contains(latitude) else {
            throw DesktopLocationValidationError.invalidLatitude
        }
        guard longitude.isFinite, (-180.0 ... 180.0).contains(longitude) else {
            throw DesktopLocationValidationError.invalidLongitude
        }
        self.latitude = latitude
        self.longitude = longitude
    }

    static func parse(
        latitudeText: String,
        longitudeText: String
    ) -> Result<Self, DesktopLocationValidationError> {
        let latitudeText = latitudeText.trimmingCharacters(in: .whitespacesAndNewlines)
        let longitudeText = longitudeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !latitudeText.isEmpty else { return .failure(.missingLatitude) }
        guard !longitudeText.isEmpty else { return .failure(.missingLongitude) }
        guard let latitude = decimalValue(latitudeText) else { return .failure(.invalidLatitude) }
        guard let longitude = decimalValue(longitudeText) else { return .failure(.invalidLongitude) }
        do {
            return .success(try Self(latitude: latitude, longitude: longitude))
        } catch let error as DesktopLocationValidationError {
            return .failure(error)
        } catch {
            preconditionFailure("DesktopLocationCoordinate exposes only typed validation errors")
        }
    }

    static func parsePair(_ text: String) -> Result<Self, DesktopLocationValidationError> {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.malformedPair) }

        let components: [Substring]
        if text.contains(";") {
            components = text.split(separator: ";", omittingEmptySubsequences: false)
        } else if text.contains(",") {
            components = text.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
        } else {
            components = text.split(whereSeparator: { $0.isWhitespace })
        }
        guard components.count == 2 else { return .failure(.malformedPair) }
        return parse(latitudeText: String(components[0]), longitudeText: String(components[1]))
    }

    var latitudeText: String { Self.formatted(latitude) }
    var longitudeText: String { Self.formatted(longitude) }

    private static func decimalValue(_ text: String) -> Double? {
        Double(text.replacingOccurrences(of: ",", with: "."))
    }

    private static func formatted(_ value: Double) -> String {
        var result = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), value)
        while result.last == "0" { result.removeLast() }
        if result.last == "." { result.removeLast() }
        return result
    }
}

/// What the device's simulated location is, as the `location` topic reports it.
enum DesktopLocationApplied: Hashable, Sendable {
    /// Nothing read yet, or nothing Trail can read back (a location set outside Trail on the iOS Simulator).
    case unknown
    /// A position, titled with `place` when a teleport to a place or an arrival set it.
    case set(
        coordinates: LocationCoordinates,
        place: LocationPlace?,
        provenance: LocationAppliedProvenance
    )
    /// Trail's simulated location is off: the device reports its real (physical) or default (simulator) position.
    case cleared

    var coordinates: LocationCoordinates? {
        if case let .set(coordinates, _, _) = self { coordinates } else { nil }
    }

    var place: LocationPlace? {
        if case let .set(_, place, _) = self { place } else { nil }
    }
}

/// Whether the tab's topics have spoken yet.
enum LocationPresentationState: Hashable, Sendable {
    case inactive
    case loading
    case ready
    case failed(PresentationError)
}
