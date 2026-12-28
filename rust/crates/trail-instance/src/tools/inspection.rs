//! The device namespace of an instance is exactly one app. Logs and metrics belong to
//! its process, never to other processes on the computer running the engine.
use super::{Connection, Feature, Provider, ToolProvider, ToolSessionContext, unavailable};
use async_trait::async_trait;
use std::sync::Arc;
use std::time::{Duration, SystemTime};
use trail_base::{CapabilityRequest, EventStream, TrailResult};
use trail_diagnostics::{
    AppDataChangeObserving, AppDataContent, AppDataListSourcesRequest, AppDataReadContentRequest,
    AppDataReadTableRequest, AppDataSourceListPayload, AppDataTablePage, AppDataToolProvider,
    LogBackfillProviderPayload, LogBackfillRequest, LogFollowProviderSubscription, LogFollowRequest, LogSource,
    LogsToolProvider, PerformanceMetrics, PerformanceNote, PerformanceSample, PerformanceSampleRequest,
    PerformanceTargetSource, PerformanceToolProvider,
};

pub struct ProcessSample {
    pub process_id: Option<i64>,
    pub metrics: PerformanceMetrics,
}

/// A baseline belongs to a single running generation. One busy core is 100%.
#[derive(Default)]
pub struct CpuTime(Option<(Duration, Duration)>);

impl CpuTime {
    pub fn percent(&mut self, elapsed: Duration, cpu: Duration) -> Option<f64> {
        let (previous, used) = self.0.replace((elapsed, cpu))?;
        let interval = elapsed.checked_sub(previous)?;
        if interval.is_zero() {
            self.0 = Some((previous, used));
            return None;
        }
        Some(cpu.checked_sub(used)?.as_secs_f64() * 100.0 / interval.as_secs_f64())
    }
}

#[async_trait]
pub trait Inspection: Send + Sync {
    async fn metro(&self) -> TrailResult<trail_tools::AppMetro> {
        Err(unavailable("get_react_native"))
    }
    async fn traffic(&self, _sink: trail_tools::AppTrafficSink) -> TrailResult<trail_tools::AppTrafficReader> {
        Err(unavailable("set_network_traffic"))
    }
    async fn sample(&self) -> TrailResult<ProcessSample> {
        Err(unavailable("sample_performance"))
    }
    async fn logs(&self, _request: &LogBackfillRequest) -> TrailResult<LogBackfillProviderPayload> {
        Err(unavailable("get_logs"))
    }
    async fn follow(&self) -> TrailResult<LogFollowProviderSubscription> {
        Err(unavailable("get_logs"))
    }
    async fn sources(&self) -> TrailResult<AppDataSourceListPayload> {
        Err(unavailable("get_app_data"))
    }
    async fn content(&self, _source: &str) -> TrailResult<AppDataContent> {
        Err(unavailable("get_app_data"))
    }
    async fn table(&self, _request: &AppDataReadTableRequest) -> TrailResult<AppDataTablePage> {
        Err(unavailable("get_app_data"))
    }
    fn data_changes(&self) -> TrailResult<Option<EventStream<()>>> {
        Ok(None)
    }
}

impl Connection {
    fn inspector(&self, app: Option<&str>, feature: Feature) -> TrailResult<&dyn Inspection> {
        if let Some(app) = app {
            self.require_app(app)?;
        }
        self.require_feature(feature)?;
        self.control.inspection().ok_or_else(|| unavailable(feature.operations()[0]))
    }

    fn log_reader(&self, app: Option<&str>, source: Option<LogSource>) -> TrailResult<&dyn Inspection> {
        if source == Some(LogSource::Javascript) {
            return Err(unavailable("javascript_logs"));
        }
        self.inspector(app, Feature::Logs)
    }
}

impl Provider {
    pub(super) fn offer_inspection(self: &Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn trail_tools::AppMetroProvider>(|| self.clone());
        request.offer::<dyn trail_tools::AppTrafficProvider>(|| self.clone());
        request.offer::<dyn PerformanceToolProvider<ToolSessionContext>>(|| self.clone());
        request.offer::<dyn LogsToolProvider<ToolSessionContext>>(|| self.clone());
        request.offer::<dyn AppDataToolProvider<ToolSessionContext>>(|| self.clone());
        request.offer::<dyn AppDataChangeObserving<ToolSessionContext>>(|| self.clone());
    }
}

#[async_trait]
impl trail_tools::AppMetroProvider for Provider {
    async fn app_metro(
        &self,
        application_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<trail_tools::AppMetro> {
        self.with(context, |connection| async move {
            connection.inspector(Some(application_id), Feature::Metro)?.metro().await
        })
        .await
    }
}

#[async_trait]
impl trail_tools::AppTrafficProvider for Provider {
    async fn read_app_traffic(
        &self,
        application_id: &str,
        sink: trail_tools::AppTrafficSink,
        context: &ToolSessionContext,
    ) -> TrailResult<trail_tools::AppTrafficReader> {
        self.with(context, |connection| async move {
            connection.inspector(Some(application_id), Feature::Network)?.traffic(sink).await
        })
        .await
    }
}

#[async_trait]
impl PerformanceToolProvider<ToolSessionContext> for Provider {
    fn provider_id(&self) -> &str {
        ToolProvider::provider_id(self)
    }

    async fn sample_performance(
        &self,
        request: &PerformanceSampleRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<PerformanceSample> {
        self.with(context, |connection| async move {
            let reader = connection.inspector(request.application_id.as_deref(), Feature::Performance)?;
            let sample = reader.sample().await?;
            if request.process_id.is_some() && request.process_id != sample.process_id {
                return Err(unavailable("instance_process"));
            }
            let target = if request.process_id.is_some() {
                PerformanceTargetSource::ExplicitProcess
            } else {
                PerformanceTargetSource::Application
            };
            let mut result = PerformanceSample::new(
                context,
                SystemTime::now(),
                Some(connection.app.clone()),
                sample.process_id,
                target,
                sample.metrics.validated()?,
            );
            result.note_code = Some(PerformanceNote::MetricsPartial);
            Ok(result)
        })
        .await
    }
}

#[async_trait]
impl LogsToolProvider<ToolSessionContext> for Provider {
    fn provider_id(&self) -> &str {
        ToolProvider::provider_id(self)
    }

    async fn read_log_backfill(
        &self,
        request: &LogBackfillRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<LogBackfillProviderPayload> {
        self.with(context, |connection| async move {
            connection.log_reader(request.application_id.as_deref(), request.source)?.logs(request).await
        })
        .await
    }

    async fn follow_logs(
        &self,
        request: &LogFollowRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<LogFollowProviderSubscription> {
        self.with(context, |connection| async move {
            connection.log_reader(request.application_id.as_deref(), request.source)?.follow().await
        })
        .await
    }
}

#[async_trait]
impl AppDataToolProvider<ToolSessionContext> for Provider {
    async fn list_app_data_sources(
        &self,
        request: &AppDataListSourcesRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<AppDataSourceListPayload> {
        self.with(context, |connection| async move {
            connection.inspector(Some(&request.application_id), Feature::AppData)?.sources().await
        })
        .await
    }
    async fn read_app_data_content(
        &self,
        request: &AppDataReadContentRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<AppDataContent> {
        self.with(context, |connection| async move {
            connection.inspector(Some(&request.application_id), Feature::AppData)?.content(&request.source_id).await
        })
        .await
    }
    async fn read_app_data_table(
        &self,
        request: &AppDataReadTableRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<AppDataTablePage> {
        self.with(context, |connection| async move {
            connection.inspector(Some(&request.application_id), Feature::AppData)?.table(request).await
        })
        .await
    }
}

#[async_trait]
impl AppDataChangeObserving<ToolSessionContext> for Provider {
    async fn app_data_changes(
        &self,
        application_id: &str,
        _source_id: Option<&str>,
        context: &ToolSessionContext,
    ) -> TrailResult<EventStream<()>> {
        self.with(context, |connection| async move {
            let reader = connection.inspector(Some(application_id), Feature::AppData)?;
            Ok(reader.data_changes()?.unwrap_or_else(|| connection.events.app_data.changes(None)))
        })
        .await
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    #[test]
    fn sampling_is_relative_to_a_single_process_and_never_reports_a_fake_first_zero() {
        let mut sample = CpuTime::default();
        let ms = Duration::from_millis;
        assert_eq!(sample.percent(ms(750), ms(500)), None);
        assert_eq!(sample.percent(ms(750), ms(550)), None);
        assert_eq!(sample.percent(ms(1750), ms(2000)), Some(150.0));
        assert_eq!(sample.percent(ms(2750), ms(2000)), Some(0.0));
        assert_eq!(sample.percent(ms(10), ms(1)), None);
        assert_eq!(sample.percent(ms(1010), ms(251)), Some(25.0));
    }
}
