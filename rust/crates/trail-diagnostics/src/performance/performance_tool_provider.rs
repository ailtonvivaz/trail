use crate::context::DiagnosticsContext;
use crate::performance::{PerformanceSample, PerformanceSampleRequest};
use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

#[async_trait]
pub trait PerformanceToolProvider<C: DiagnosticsContext>: Send + Sync {
    fn provider_id(&self) -> &str;

    async fn sample_performance(
        &self,
        _request: &PerformanceSampleRequest,
        context: &C,
    ) -> TrailResult<PerformanceSample> {
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The Tools provider does not implement performance sampling.",
        )
        .detail("providerId", self.provider_id())
        .detail("deviceId", context.device_id().as_str())
        .detail("capability", "performance")
        .detail("operation", "sample"))
    }
}
