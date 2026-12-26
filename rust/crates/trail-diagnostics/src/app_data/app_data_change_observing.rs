use crate::app_data::AppDataToolProvider;
use crate::context::DiagnosticsContext;
use async_trait::async_trait;
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult};

/// A provider that can tell when an application's data folder may have changed, so the App Data
/// observation reads its sources, the open source and the open table again on a platform signal
/// instead of on a timer.
///
/// Optional: an App Data provider without it is observed on the observation's safety interval. A
/// signal carries no value, only "read again"; it may fire for files no source comes from (the
/// reader drops equal values), but it must not miss a change the read would see.
#[async_trait]
pub trait AppDataChangeObserving<C: DiagnosticsContext>: AppDataToolProvider<C> {
    /// Signals until the stream is dropped, which releases whatever the provider holds for it. A
    /// signal must not cost a device round trip. `source_id` names the one source the observer
    /// reads (its content), `None` for the source list: a source the platform cannot signal may add
    /// its own cadence for that observer only.
    async fn app_data_changes(
        &self,
        application_id: &str,
        source_id: Option<&str>,
        context: &C,
    ) -> TrailResult<EventStream<()>>;
}

/// The answer for a provider without a change signal: the observer then re-reads on its safety
/// interval only.
pub fn app_data_observation_unavailable(provider_id: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "The Tool provider does not signal App Data changes.")
        .detail("providerId", provider_id)
        .detail("capability", "appData")
        .detail("operation", "observe")
}
