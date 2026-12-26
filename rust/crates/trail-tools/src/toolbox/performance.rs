use super::{ToolSessionContext, TrailToolbox};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{PerformanceSample, PerformanceSampleRequest, PerformanceToolProvider};
use trail_session::DeviceSessionAccess;

impl TrailToolbox {
    pub async fn sample_performance(
        &self,
        request: &PerformanceSampleRequest,
        access: &DeviceSessionAccess,
    ) -> TrailResult<PerformanceSample> {
        let context = ToolSessionContext::new(access);
        let (base, provider) = self.tool::<dyn PerformanceToolProvider<ToolSessionContext>>(&context, |base| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The selected Tools provider does not implement performance sampling.",
            )
            .detail("providerId", base.provider_id())
            .detail("capability", "performance")
            .detail("operation", "sample")
        })?;
        let sample = provider.sample_performance(request, &context).await?;
        if sample.device_id != *context.device_id()
            || sample.session_id != context.session_id()
            || sample.generation != context.generation()
        {
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                "The performance provider returned a sample for a different Session.",
            )
            .detail("providerId", base.provider_id())
            .detail("expectedDeviceId", context.device_id().as_str())
            .detail("actualDeviceId", sample.device_id.as_str())
            .detail("expectedSessionId", context.session_id())
            .detail("actualSessionId", &sample.session_id)
            .detail("expectedGeneration", context.generation().to_string())
            .detail("actualGeneration", sample.generation.to_string()));
        }
        Ok(sample)
    }
}
