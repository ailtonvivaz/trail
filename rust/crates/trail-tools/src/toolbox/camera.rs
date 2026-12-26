use super::{ToolSessionContext, TrailToolbox};
use crate::camera::{
    CameraActivationConfirmationResult, CameraCodesResult, CameraDescriptionResult, CameraHealthChangeObserving,
    CameraMutationPayload, CameraMutationResult, CameraPreviewRequest, CameraPreviewResult, CameraRuntimeHealthPayload,
    CameraRuntimeHealthResult, CameraSourceSelection, CameraToolProvider, HostCameraCatalog,
};
use std::sync::Arc;
use trail_base::{Buffering, EventStream, OwnedTask, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_session::DeviceSessionAccess;

impl TrailToolbox {
    pub async fn list_host_cameras(&self, access: &DeviceSessionAccess) -> TrailResult<HostCameraCatalog> {
        let (context, provider) = self.camera_provider(access)?;
        provider.list_host_cameras(&context).await
    }

    pub async fn describe_camera(&self, access: &DeviceSessionAccess) -> TrailResult<CameraDescriptionResult> {
        let (context, provider) = self.camera_provider(access)?;
        let description = provider.describe_camera(&context).await?;
        Ok(CameraDescriptionResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            description,
        })
    }

    pub async fn set_camera_source(
        &self,
        selection: &CameraSourceSelection,
        access: &DeviceSessionAccess,
    ) -> TrailResult<CameraMutationResult> {
        let (context, provider) = self.camera_provider(access)?;
        Ok(mutation_result(provider.set_camera_source(selection, &context).await?, &context))
    }

    pub async fn clear_camera(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        let (context, provider) = self.camera_provider(access)?;
        Ok(mutation_result(provider.clear_camera(&context).await?, &context))
    }

    /// Cleanup clear (daemon shutdown, Session retiring): off, with the person's choice kept.
    pub async fn clear_camera_keeping_selection(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<CameraMutationResult> {
        let (context, provider) = self.camera_provider(access)?;
        Ok(mutation_result(provider.clear_camera_keeping_selection(&context).await?, &context))
    }

    pub async fn camera_runtime_health(&self, access: &DeviceSessionAccess) -> TrailResult<CameraRuntimeHealthResult> {
        let (context, provider) = self.camera_provider(access)?;
        Ok(health_result(provider.camera_runtime_health(&context).await?, &context))
    }

    pub async fn restart_camera_runtime(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        let (context, provider) = self.camera_provider(access)?;
        Ok(mutation_result(provider.restart_camera_runtime(&context).await?, &context))
    }

    pub async fn release_camera_runtime(&self, access: &DeviceSessionAccess) -> TrailResult<CameraMutationResult> {
        let (context, provider) = self.camera_provider(access)?;
        Ok(mutation_result(provider.release_camera_runtime(&context).await?, &context))
    }

    pub async fn confirm_camera_active(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<CameraActivationConfirmationResult> {
        let (context, provider) = self.camera_provider(access)?;
        let payload = provider.confirm_camera_active(&context).await?;
        Ok(CameraActivationConfirmationResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            confirmed: payload.confirmed,
            runtime: payload.runtime,
        })
    }

    pub async fn camera_preview(
        &self,
        request: &CameraPreviewRequest,
        access: &DeviceSessionAccess,
    ) -> TrailResult<CameraPreviewResult> {
        let (context, provider) = self.camera_provider(access)?;
        let payload = provider.camera_preview(request, &context).await?;
        Ok(CameraPreviewResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            frame: payload.frame,
        })
    }

    pub async fn read_camera_codes(&self, access: &DeviceSessionAccess) -> TrailResult<CameraCodesResult> {
        let (context, provider) = self.camera_provider(access)?;
        let payload = provider.read_camera_codes(&context).await?;
        Ok(CameraCodesResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            codes: payload.codes,
        })
    }

    /// Opens the provider's producer health events for the Session behind `access`. A provider
    /// without them answers `capability_unavailable`. The caller keeps that Session's lease while
    /// it consumes the stream; each result carries the Session's identity.
    pub async fn observe_camera_health_changes(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<EventStream<CameraRuntimeHealthResult>> {
        let context = ToolSessionContext::new(access);
        let (_, observing) = self.tool::<dyn CameraHealthChangeObserving>(&context, |base| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Tool provider does not signal Camera producer health changes.",
            )
            .detail("providerId", base.provider_id())
            .detail("capability", "camera")
            .detail("operation", "observe-health")
        })?;
        let mut payloads = observing.camera_health_changes(&context).await?;
        let (sender, results) = event_stream(Buffering::Newest(1));
        let output = sender.clone();
        let relay = OwnedTask::spawn(async move {
            while let Some(payload) = payloads.next().await {
                output.send(health_result(payload, &context));
            }
            output.finish();
        });
        sender.on_termination(move |_| relay.cancel());
        Ok(results)
    }

    fn camera_provider(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<(ToolSessionContext, Arc<dyn CameraToolProvider>)> {
        let context = ToolSessionContext::new(access);
        let (_, provider) = self.tool::<dyn CameraToolProvider>(&context, |base| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "The Tool provider does not implement Camera.")
                .detail("providerId", base.provider_id())
                .detail("capability", "camera")
        })?;
        Ok((context, provider))
    }
}

fn mutation_result(payload: CameraMutationPayload, context: &ToolSessionContext) -> CameraMutationResult {
    CameraMutationResult {
        device_id: context.device_id().clone(),
        session_id: context.session_id().to_owned(),
        generation: context.generation(),
        report: payload.report,
    }
}

fn health_result(payload: CameraRuntimeHealthPayload, context: &ToolSessionContext) -> CameraRuntimeHealthResult {
    CameraRuntimeHealthResult {
        device_id: context.device_id().clone(),
        session_id: context.session_id().to_owned(),
        generation: context.generation(),
        healthy: payload.healthy,
        runtime: payload.runtime,
    }
}
