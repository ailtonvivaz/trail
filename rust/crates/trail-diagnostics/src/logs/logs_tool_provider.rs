use crate::context::DiagnosticsContext;
use crate::logs::{LogBackfillProviderPayload, LogBackfillRequest, LogFollowProviderSubscription, LogFollowRequest};
use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

/// Typed native implementation of finite log reads for one device namespace.
///
/// Callers receive a concrete request and concrete payload, and providers cannot accept arbitrary
/// operation names or values.
#[async_trait]
pub trait LogsToolProvider<C: DiagnosticsContext>: Send + Sync {
    fn provider_id(&self) -> &str;

    async fn read_log_backfill(
        &self,
        request: &LogBackfillRequest,
        context: &C,
    ) -> TrailResult<LogBackfillProviderPayload>;

    async fn follow_logs(
        &self,
        _request: &LogFollowRequest,
        context: &C,
    ) -> TrailResult<LogFollowProviderSubscription> {
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "The Tool provider does not implement log follow.")
            .detail("providerId", self.provider_id())
            .detail("capability", "logs")
            .detail("operation", "follow")
            .detail("deviceId", context.device_id().as_str()))
    }
}
