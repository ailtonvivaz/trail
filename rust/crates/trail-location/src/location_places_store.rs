use crate::json_file;
use crate::location_place::LocationPlace;
use crate::location_places_models::{
    LocationPlacesError, LocationPlacesLimits, LocationPlacesSnapshot, PlaceChanges, SavedLocationPlace,
};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};
use time::OffsetDateTime;
use uuid::Uuid;

const SCHEMA_VERSION: i64 = 1;

#[derive(Serialize)]
struct StorageEnvelopeRef<'a> {
    #[serde(rename = "schemaVersion")]
    schema_version: i64,
    places: &'a [SavedLocationPlace],
}

#[derive(Deserialize)]
struct StorageEnvelope {
    #[serde(rename = "schemaVersion")]
    schema_version: i64,
    places: Vec<SavedLocationPlace>,
}

/// Saved and recent places, one JSON file. A change is visible only after it is on disk.
pub struct LocationPlacesStore {
    file_path: PathBuf,
    current: Mutex<LocationPlacesSnapshot>,
}

impl LocationPlacesStore {
    pub fn new(file_path: impl Into<PathBuf>) -> Result<Self, LocationPlacesError> {
        let file_path = file_path.into();
        let current = Mutex::new(load(&file_path)?);
        Ok(Self { file_path, current })
    }

    fn lock(&self) -> MutexGuard<'_, LocationPlacesSnapshot> {
        // The snapshot is replaced whole, so a panic cannot leave it half changed.
        self.current.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn snapshot(&self) -> LocationPlacesSnapshot {
        self.lock().clone()
    }

    /// Inserts a place, or replaces the editable fields of a saved one (name, detail, coordinates,
    /// resolver ID, pin); an existing place keeps its `last_used_at` and `created_at`.
    pub fn upsert(&self, place: SavedLocationPlace) -> Result<LocationPlacesSnapshot, LocationPlacesError> {
        let mut current = self.lock();
        let mut places = current.places.clone();
        if let Some(index) = places.iter().position(|stored| stored.id == place.id) {
            // A save or a pin sends the client's copy, which can predate a use the daemon recorded
            // (`remember`): the use history and creation time belong to the stored place.
            let stored = &places[index];
            places[index] = SavedLocationPlace::new(
                place.id,
                &place.name,
                place.detail.as_deref(),
                place.coordinates,
                place.place_id.as_deref(),
                place.pinned,
                stored.last_used_at,
                stored.created_at,
                place.updated_at.max(stored.created_at),
            )?;
        } else {
            places.push(place);
        }
        let candidate = LocationPlacesSnapshot::new(places)?.pruning_recents()?;
        self.commit(&mut current, candidate)
    }

    /// Records a use of `place` (teleport, trip start): upsert by `place_id`, else by proximity and
    /// name, `last_used_at = date`, unpinned recents pruned to `MAXIMUM_UNPINNED_RECENTS`.
    pub fn remember(
        &self,
        place: &LocationPlace,
        date: OffsetDateTime,
    ) -> Result<LocationPlacesSnapshot, LocationPlacesError> {
        let mut current = self.lock();
        let candidate = current.remembering(place, date)?;
        self.commit(&mut current, candidate)
    }

    /// Pins or unpins a saved place. Unpinning can push the unpinned count over the limit, so it
    /// prunes.
    pub fn set_pinned(
        &self,
        id: Uuid,
        pinned: bool,
        date: OffsetDateTime,
    ) -> Result<LocationPlacesSnapshot, LocationPlacesError> {
        let mut current = self.lock();
        let Some(index) = current.places.iter().position(|place| place.id == id) else {
            return Err(LocationPlacesError::InvalidValue {
                field: "id",
                reason: "no saved place has this identifier".into(),
            });
        };
        let mut places = current.places.clone();
        places[index] = places[index].replacing(PlaceChanges { pinned: Some(pinned), ..Default::default() }, date)?;
        let candidate = LocationPlacesSnapshot::new(places)?.pruning_recents()?;
        self.commit(&mut current, candidate)
    }

    pub fn remove_place(&self, id: Uuid) -> Result<LocationPlacesSnapshot, LocationPlacesError> {
        let mut current = self.lock();
        let candidate =
            LocationPlacesSnapshot::new(current.places.iter().filter(|place| place.id != id).cloned().collect())?;
        self.commit(&mut current, candidate)
    }

    pub fn replace(&self, snapshot: LocationPlacesSnapshot) -> Result<LocationPlacesSnapshot, LocationPlacesError> {
        let mut current = self.lock();
        let validated = LocationPlacesSnapshot::new(snapshot.places)?.pruning_recents()?;
        self.commit(&mut current, validated)
    }

    fn commit(
        &self,
        current: &mut LocationPlacesSnapshot,
        candidate: LocationPlacesSnapshot,
    ) -> Result<LocationPlacesSnapshot, LocationPlacesError> {
        let envelope = StorageEnvelopeRef { schema_version: SCHEMA_VERSION, places: &candidate.places };
        let data = json_file::encode(&envelope).map_err(|error| LocationPlacesError::StorageFailure {
            operation: "encode",
            description: error.to_string(),
        })?;
        if data.len() > LocationPlacesLimits::MAXIMUM_STORE_BYTES {
            return Err(too_large());
        }
        json_file::write_atomically(&self.file_path, &data).map_err(|error| LocationPlacesError::StorageFailure {
            operation: "write",
            description: error.to_string(),
        })?;
        *current = candidate.clone();
        Ok(candidate)
    }
}

fn too_large() -> LocationPlacesError {
    LocationPlacesError::LimitExceeded {
        resource: "location places bytes",
        maximum: LocationPlacesLimits::MAXIMUM_STORE_BYTES,
    }
}

fn load(file_path: &Path) -> Result<LocationPlacesSnapshot, LocationPlacesError> {
    let read_failure = |description: String| LocationPlacesError::StorageFailure { operation: "read", description };
    let data = match std::fs::read(file_path) {
        Ok(data) => data,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return LocationPlacesSnapshot::new(Vec::new()),
        Err(error) => return Err(read_failure(error.to_string())),
    };
    if data.len() > LocationPlacesLimits::MAXIMUM_STORE_BYTES {
        return Err(too_large());
    }
    let envelope: StorageEnvelope = serde_json::from_slice(&data).map_err(|error| read_failure(error.to_string()))?;
    if envelope.schema_version != SCHEMA_VERSION {
        return Err(LocationPlacesError::CorruptStore);
    }
    LocationPlacesSnapshot::new(envelope.places)
}
