use super::{ToolSessionContext, TrailToolbox};
use std::sync::Arc;
use trail_base::TrailResult;
use trail_location::{
    LocationAppliedProvenance, LocationCoordinates, LocationMutationResult, LocationPlace, LocationReadbackResult,
    LocationSessionAccess, LocationToolProvider, location_provider_missing,
};
use trail_session::DeviceSessionAccess;

impl TrailToolbox {
    pub async fn current_location(&self, access: &DeviceSessionAccess) -> TrailResult<LocationReadbackResult> {
        let (session, provider) = self.location_provider(access)?;
        self.location_tools.current_location(&session, &provider).await
    }

    pub async fn set_location(
        &self,
        coordinates: LocationCoordinates,
        place: Option<LocationPlace>,
        provenance: LocationAppliedProvenance,
        access: &DeviceSessionAccess,
    ) -> TrailResult<LocationMutationResult> {
        let (session, provider) = self.location_provider(access)?;
        self.location_tools.set_location(coordinates, place, provenance, &session, &provider).await
    }

    pub async fn clear_location(&self, access: &DeviceSessionAccess) -> TrailResult<LocationMutationResult> {
        let (session, provider) = self.location_provider(access)?;
        self.location_tools.clear_location(&session, &provider).await
    }

    /// Writes the position Trail last applied in this Session to disk. A trip applies its steps in
    /// memory only; its controller calls this where the trip pauses or ends.
    pub fn persist_applied_location(&self, access: &DeviceSessionAccess) {
        let session: Arc<dyn LocationSessionAccess> = Arc::new(ToolSessionContext::new(access));
        self.location_tools.persist_applied_location(&session);
    }

    fn location_provider(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<(Arc<dyn LocationSessionAccess>, Arc<dyn LocationToolProvider>)> {
        let context = ToolSessionContext::new(access);
        let (_, provider) = self.tool::<dyn LocationToolProvider>(&context, |base| {
            location_provider_missing(base.provider_id(), context.device_id().namespace())
        })?;
        Ok((Arc::new(context), provider))
    }
}
