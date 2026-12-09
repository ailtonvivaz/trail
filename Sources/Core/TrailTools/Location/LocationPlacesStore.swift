import Foundation

public actor LocationPlacesStore {
    private static let schemaVersion = 1

    private let fileURL: URL
    private var current: LocationPlacesSnapshot

    public init(fileURL: URL) throws {
        self.fileURL = fileURL
        self.current = try Self.load(from: fileURL)
    }

    public func snapshot() -> LocationPlacesSnapshot {
        current
    }

    /// Inserts a place, or replaces the editable fields of a saved one (name, detail, coordinates,
    /// resolver ID, pin); an existing place keeps its `lastUsedAt` and `createdAt`.
    @discardableResult
    public func upsert(_ place: SavedLocationPlace) throws -> LocationPlacesSnapshot {
        var places = current.places
        if let index = places.firstIndex(where: { $0.id == place.id }) {
            // A save or a pin sends the client's copy, which can predate a use the daemon recorded
            // (`remember`): the use history and creation time belong to the stored place.
            let stored = places[index]
            places[index] = try SavedLocationPlace(
                id: place.id,
                name: place.name,
                detail: place.detail,
                coordinates: place.coordinates,
                placeID: place.placeID,
                pinned: place.pinned,
                lastUsedAt: stored.lastUsedAt,
                createdAt: stored.createdAt,
                updatedAt: max(place.updatedAt, stored.createdAt)
            )
        } else {
            places.append(place)
        }
        let candidate = try LocationPlacesSnapshot(places: places).pruningRecents()
        try persist(candidate)
        current = candidate
        return candidate
    }

    /// Records a use of `place` (teleport, trip start): upsert by `placeID`, else by proximity and
    /// name, `lastUsedAt = date`, unpinned recents pruned to `maximumUnpinnedRecents`.
    @discardableResult
    public func remember(_ place: LocationPlace, at date: Date = Date()) throws -> LocationPlacesSnapshot {
        let candidate = try current.remembering(place, at: date)
        try persist(candidate)
        current = candidate
        return candidate
    }

    /// Pins or unpins a saved place. Unpinning can push the unpinned count over the limit, so it prunes.
    @discardableResult
    public func setPinned(id: UUID, pinned: Bool, at date: Date = Date()) throws -> LocationPlacesSnapshot {
        guard let index = current.places.firstIndex(where: { $0.id == id }) else {
            throw LocationPlacesError.invalidValue(field: "id", reason: "no saved place has this identifier")
        }
        var places = current.places
        places[index] = try places[index].replacing(pinned: pinned, updatedAt: date)
        let candidate = try LocationPlacesSnapshot(places: places).pruningRecents()
        try persist(candidate)
        current = candidate
        return candidate
    }

    @discardableResult
    public func removePlace(id: UUID) throws -> LocationPlacesSnapshot {
        let candidate = try LocationPlacesSnapshot(places: current.places.filter { $0.id != id })
        try persist(candidate)
        current = candidate
        return candidate
    }

    @discardableResult
    public func replace(with snapshot: LocationPlacesSnapshot) throws -> LocationPlacesSnapshot {
        let validated = try LocationPlacesSnapshot(places: snapshot.places).pruningRecents()
        try persist(validated)
        current = validated
        return validated
    }

    private func persist(_ snapshot: LocationPlacesSnapshot) throws {
        let envelope = StorageEnvelope(
            schemaVersion: Self.schemaVersion,
            places: snapshot.places
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do {
            data = try encoder.encode(envelope)
        } catch {
            throw LocationPlacesError.storageFailure(operation: "encode", description: String(reflecting: error))
        }
        guard data.count <= LocationPlacesLimits.maximumStoreBytes else {
            throw LocationPlacesError.limitExceeded(
                resource: "location places bytes",
                maximum: LocationPlacesLimits.maximumStoreBytes
            )
        }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            throw LocationPlacesError.storageFailure(operation: "write", description: String(reflecting: error))
        }
    }

    private static func load(from fileURL: URL) throws -> LocationPlacesSnapshot {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return try LocationPlacesSnapshot()
        }
        do {
            let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
            guard data.count <= LocationPlacesLimits.maximumStoreBytes else {
                throw LocationPlacesError.limitExceeded(
                    resource: "location places bytes",
                    maximum: LocationPlacesLimits.maximumStoreBytes
                )
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let envelope = try decoder.decode(StorageEnvelope.self, from: data)
            guard envelope.schemaVersion == schemaVersion else {
                throw LocationPlacesError.corruptStore
            }
            return try LocationPlacesSnapshot(places: envelope.places)
        } catch let error as LocationPlacesError {
            throw error
        } catch {
            throw LocationPlacesError.storageFailure(operation: "read", description: String(reflecting: error))
        }
    }
}

private struct StorageEnvelope: Codable, Sendable {
    let schemaVersion: Int
    let places: [SavedLocationPlace]
}
