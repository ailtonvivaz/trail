use crate::location_applied_state_store::{LocationAppliedStateStore, LocationSessionKey, TrackedState};
use crate::location_models::{
    LocationAppliedProvenance, LocationAppliedState, LocationCoordinates, LocationMutation,
    LocationMutationResult, LocationReadbackResult,
};
use crate::location_place::LocationPlace;
use crate::location_places_models::LOG;
use async_trait::async_trait;
use futures_core::future::BoxFuture;
use std::sync::Arc;
use trail_base::{Capabilities, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;

/// What location needs of a device Session. A provider asks it for whatever else it needs
/// through [`Capabilities`].
#[async_trait]
pub trait LocationSessionAccess: Capabilities {
    fn device_id(&self) -> &DeviceId;
    fn session_id(&self) -> &str;
    fn generation(&self) -> u64;
    /// Changes when the device restarts or is erased.
    fn boot_identity(&self) -> &str;

    /// Runs `mutation` in the Session's order, after what was asked before it. `changes_device`
    /// is false for work that only has to wait its turn.
    async fn perform_ordered_mutation(
        &self,
        label: &'static str,
        changes_device: bool,
        mutation: BoxFuture<'static, TrailResult<()>>,
    ) -> TrailResult<()>;
}

#[async_trait]
pub trait LocationToolProvider: Send + Sync {
    fn provider_id(&self) -> &str;

    async fn set_location(
        &self,
        coordinates: LocationCoordinates,
        access: &Arc<dyn LocationSessionAccess>,
    ) -> TrailResult<()>;

    async fn clear_location(&self, access: &Arc<dyn LocationSessionAccess>) -> TrailResult<()>;

    /// The location the device reports now, when the provider can read it back. `None` keeps the
    /// state Trail applied in this Session as the answer.
    async fn read_device_location(
        &self,
        _access: &Arc<dyn LocationSessionAccess>,
    ) -> TrailResult<Option<LocationCoordinates>> {
        Ok(None)
    }
}

/// The failure of a device whose Tool provider has no location simulation.
pub fn location_provider_missing(provider_id: &str, namespace: DeviceNamespace) -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "The Tool provider does not implement location simulation.",
    )
    .detail("providerId", provider_id)
    .detail("namespace", namespace.as_str())
    .detail("capability", "location")
}

fn session_key(access: &Arc<dyn LocationSessionAccess>) -> LocationSessionKey {
    LocationSessionKey::new(access.device_id().clone(), access.session_id(), access.generation())
}

/// Reading, applying and clearing a device's location, keeping what was applied.
#[derive(Clone)]
pub struct LocationTools {
    pub state_store: Arc<LocationAppliedStateStore>,
}

impl LocationTools {
    pub fn new(state_store: Arc<LocationAppliedStateStore>) -> Self {
        Self { state_store }
    }

    pub async fn current_location(
        &self,
        access: &Arc<dyn LocationSessionAccess>,
        provider: &Arc<dyn LocationToolProvider>,
    ) -> TrailResult<LocationReadbackResult> {
        access.perform_ordered_mutation("tools.location.current", false, Box::pin(async { Ok(()) })).await?;
        let key = session_key(access);
        let applied = self.state_store.state(&key);
        let device_read = match provider.read_device_location(access).await {
            Ok(read) => read,
            Err(error) if error.code == TrailErrorCode::Cancelled => return Err(error),
            Err(error) => {
                // The applied state still answers; the read is best-effort.
                LOG.debug(
                    "Device location read failed; answering with the applied state",
                    &[
                        ("cause", LogValue::error(&error)),
                        ("device", LogValue::private(access.device_id().as_str())),
                    ],
                );
                None
            }
        };
        let result = |state| LocationReadbackResult {
            device_id: access.device_id().clone(),
            session_id: access.session_id().to_owned(),
            generation: access.generation(),
            state,
        };
        if let Some(device) = device_read {
            // The device is the truth; what Trail applied only names how it got there.
            let state = match applied {
                TrackedState::Applied(LocationAppliedState::Set { coordinates, provenance, revision, place })
                    if coordinates.is_same_place(device) =>
                {
                    LocationAppliedState::Set { coordinates, provenance, revision, place }
                }
                _ => LocationAppliedState::Set {
                    coordinates: device,
                    provenance: LocationAppliedProvenance::Direct,
                    revision: 0,
                    place: None,
                },
            };
            return Ok(result(state));
        }
        // Nothing known in memory (daemon restarted): adopt what was persisted for this device.
        let known = match applied {
            TrackedState::Unknown => self.state_store.state_adopting_persisted(&key, access.boot_identity()),
            applied => applied,
        };
        match known {
            TrackedState::Unknown => Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Trail has not applied a location state in this Session.",
            )
            .detail("providerId", provider.provider_id())
            .detail("deviceId", access.device_id().as_str())
            .detail("sessionId", access.session_id())
            .detail("generation", access.generation().to_string())
            .detail("capability", "location")
            .detail("operation", "current")
            .detail("state", "unknown")),
            TrackedState::Applied(state) => Ok(result(state)),
        }
    }

    pub async fn set_location(
        &self,
        coordinates: LocationCoordinates,
        place: Option<LocationPlace>,
        provenance: LocationAppliedProvenance,
        access: &Arc<dyn LocationSessionAccess>,
        provider: &Arc<dyn LocationToolProvider>,
    ) -> TrailResult<LocationMutationResult> {
        let (store, session, tool) = (self.state_store.clone(), access.clone(), provider.clone());
        access
            .perform_ordered_mutation(
                "tools.location.set",
                true,
                Box::pin(async move {
                    tool.set_location(coordinates, &session).await?;
                    store.record_set(coordinates, place, provenance, &session_key(&session), session.boot_identity());
                    Ok(())
                }),
            )
            .await?;
        Ok(mutation_result(access, LocationMutation::Set, Some(coordinates)))
    }

    /// Writes the position Trail last applied in this Session to disk. A trip applies its steps
    /// in memory only; the controller calls this where the trip pauses or ends.
    pub fn persist_applied_location(&self, access: &Arc<dyn LocationSessionAccess>) {
        self.state_store.persist_current(&session_key(access), access.boot_identity());
    }

    pub async fn clear_location(
        &self,
        access: &Arc<dyn LocationSessionAccess>,
        provider: &Arc<dyn LocationToolProvider>,
    ) -> TrailResult<LocationMutationResult> {
        let (store, session, tool) = (self.state_store.clone(), access.clone(), provider.clone());
        access
            .perform_ordered_mutation(
                "tools.location.clear",
                true,
                Box::pin(async move {
                    tool.clear_location(&session).await?;
                    store.record_clear(LocationAppliedProvenance::Direct, &session_key(&session));
                    Ok(())
                }),
            )
            .await?;
        Ok(mutation_result(access, LocationMutation::Clear, None))
    }
}

fn mutation_result(
    access: &Arc<dyn LocationSessionAccess>,
    mutation: LocationMutation,
    coordinates: Option<LocationCoordinates>,
) -> LocationMutationResult {
    LocationMutationResult {
        device_id: access.device_id().clone(),
        session_id: access.session_id().to_owned(),
        generation: access.generation(),
        mutation,
        coordinates,
    }
}
