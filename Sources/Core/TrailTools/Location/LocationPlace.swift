import Foundation

/// A named point on the map: what a client picked, what a search returned, what the applied state
/// titles. The daemon never stores localized text, so `name` is the resolver's or the caller's own.
public struct LocationPlace: Codable, Hashable, Sendable {
    public static let maximumDetailBytes = 256
    public static let maximumPlaceIDBytes = 512

    /// Validated like saved place names (1...256 UTF-8 bytes after trimming).
    public let name: String
    /// Address line, at most 256 UTF-8 bytes; empty is stored as `nil`.
    public let detail: String?
    public let coordinates: LocationCoordinates
    /// Opaque resolver id (MapKit: `MKMapItem.Identifier.rawValue`), at most 512 UTF-8 bytes.
    public let placeID: String?

    public init(
        name: String,
        detail: String? = nil,
        coordinates: LocationCoordinates,
        placeID: String? = nil
    ) throws {
        self.name = try LocationPlacesContract.validatedName(name)
        self.detail = try LocationPlacesContract.validatedDetail(detail)
        try LocationPlacesContract.validate(coordinates)
        self.coordinates = coordinates
        self.placeID = try LocationPlacesContract.validatedPlaceID(placeID)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(
                name: container.decode(String.self, forKey: .name),
                detail: container.decodeIfPresent(String.self, forKey: .detail),
                coordinates: container.decode(LocationCoordinates.self, forKey: .coordinates),
                placeID: container.decodeIfPresent(String.self, forKey: .placeID)
            )
        } catch {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid location place.", underlyingError: error)
            )
        }
    }
}
