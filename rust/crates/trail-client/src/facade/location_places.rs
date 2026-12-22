//! Saving and pinning a place, on top of the stored list.

use time::OffsetDateTime;
use trail_api as api;
use trail_client_models::{LocationCoordinates, LocationPlacesSnapshot, Timestamp};
use uuid::Uuid;

use super::{mapped, send};
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    /// Writes a place; a saved one keeps its creation time, pin and last use unless the caller
    /// changes them.
    pub async fn save_location_place(
        &self,
        id: Option<Uuid>,
        name: &str,
        detail: Option<&str>,
        coordinates: LocationCoordinates,
        place_id: Option<&str>,
        pinned: Option<bool>,
    ) -> TrailClientResult<LocationPlacesSnapshot> {
        let snapshot = self.location_places().await?;
        let place = snapshot.saving_place(
            id.unwrap_or_else(Uuid::new_v4),
            name,
            detail.map(str::to_owned),
            coordinates,
            place_id.map(str::to_owned),
            pinned,
            Timestamp(OffsetDateTime::now_utc()),
        );
        self.upsert_location_place(&place).await
    }

    /// Pins or unpins a saved place; the daemon changes only the pin on its stored copy.
    pub async fn set_location_place_pinned(&self, id: Uuid, pinned: bool) -> TrailClientResult<LocationPlacesSnapshot> {
        let request = api::LocationPlacePinRequest { id: id.to_string().to_uppercase(), pinned };
        mapped(send!(self, set_location_place_pinned, request))
    }
}
