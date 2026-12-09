import Foundation

extension LocationPlacesSnapshot {
    /// The place to upsert: a saved place keeps its creation time, pin and last use unless the
    /// caller changes them; a new one starts now, unpinned.
    public func savingPlace(
        id: UUID,
        name: String,
        detail: String? = nil,
        coordinates: LocationCoordinates,
        placeID: String? = nil,
        pinned: Bool? = nil,
        now: Date = .now
    ) -> SavedLocationPlace {
        let existing = places.first(where: { $0.id == id })
        let createdAt = existing?.createdAt ?? now
        return SavedLocationPlace(
            id: id,
            name: name,
            detail: detail,
            coordinates: coordinates,
            placeID: placeID,
            pinned: pinned ?? existing?.pinned ?? false,
            lastUsedAt: existing?.lastUsedAt ?? now,
            createdAt: createdAt,
            updatedAt: max(now, createdAt)
        )
    }
}

extension TrailClient {
    /// Saves a place by name and coordinates. Omitting `id` adds a new place; `pinned` nil keeps
    /// a saved place's pin.
    public func saveLocationPlace(
        id: UUID? = nil,
        name: String,
        detail: String? = nil,
        coordinates: LocationCoordinates,
        placeID: String? = nil,
        pinned: Bool? = nil
    ) async throws -> LocationPlacesSnapshot {
        let snapshot = try await locationPlaces()
        return try await upsertLocationPlace(
            snapshot.savingPlace(
                id: id ?? UUID(),
                name: name,
                detail: detail,
                coordinates: coordinates,
                placeID: placeID,
                pinned: pinned
            )
        )
    }

    /// Pins or unpins a saved place (the app's pin button, `trail location place
    /// pin|unpin`): the daemon changes only the pin on its stored copy. Fails with
    /// `invalidArgument` when no saved place has the id.
    public func setLocationPlacePinned(
        id: UUID,
        pinned: Bool
    ) async throws -> LocationPlacesSnapshot {
        try await withEnsuredHostWire { try await $0.setLocationPlacePinned(id: id, pinned: pinned) }
    }
}
