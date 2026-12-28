//! The agent measures this one app process. Its display link is not a count of
//! rendered frames. Its console contains structured test events, not the Mac log.
mod data;
mod logs;
pub(crate) mod metro;
mod network;

use super::{Control, Inner};
use async_trait::async_trait;
use serde::Deserialize;
use serde_json::json;
use std::time::Duration;
use trail_base::TrailResult;
use trail_diagnostics::{
    AppDataContent, AppDataReadTableRequest, AppDataSourceListPayload, AppDataTablePage, LogBackfillProviderPayload,
    LogBackfillRequest, LogFollowProviderSubscription, PerformanceHangMetrics, PerformanceHangState,
    PerformanceMemoryMetrics, PerformanceMetrics,
};
use trail_instance::{Inspection, ProcessSample, invalid_reply};

#[derive(Deserialize)]
struct Reading {
    elapsed_ms: u64,
    cpu_user_us: u64,
    cpu_system_us: u64,
    resident_bytes: u64,
    footprint_bytes: u64,
    main_state: String,
    main_delay_ms: u64,
}

impl Reading {
    fn metrics(self, cpu: &mut trail_instance::CpuTime) -> TrailResult<PerformanceMetrics> {
        let state = match self.main_state.as_str() {
            "starting" => None,
            "responsive" => Some(PerformanceHangState::Responsive),
            "stalled" => Some(PerformanceHangState::Stale),
            _ => return Err(invalid_reply("diagnostic_state")),
        };
        let used = self.cpu_user_us.checked_add(self.cpu_system_us).ok_or_else(|| invalid_reply("diagnostic_cpu"))?;
        Ok(PerformanceMetrics {
            cpu_percent: cpu.percent(Duration::from_millis(self.elapsed_ms), Duration::from_micros(used)),
            resident_memory_bytes: Some(self.resident_bytes),
            memory: Some(PerformanceMemoryMetrics {
                physical_footprint_bytes: Some(self.footprint_bytes),
                ..Default::default()
            }),
            hang: state.map(|state| PerformanceHangMetrics {
                state,
                observed_stall_milliseconds: (state == PerformanceHangState::Stale)
                    .then_some(self.main_delay_ms as f64),
                reason_code: None,
            }),
            ..Default::default()
        })
    }
}

impl Inner {
    async fn reading(&self) -> TrailResult<Reading> {
        let reply = self.exchange("diagnostics", "", json!({})).await?;
        serde_json::from_value(reply.value).map_err(|_| invalid_reply("diagnostic_sample"))
    }
}

#[async_trait]
impl Inspection for Control {
    async fn metro(&self) -> TrailResult<trail_tools::AppMetro> {
        let inner = self.run.current.read().await;
        metro::read(&inner).await
    }

    async fn traffic(&self, sink: trail_tools::AppTrafficSink) -> TrailResult<trail_tools::AppTrafficReader> {
        network::open(&self.run, sink).await
    }

    async fn sample(&self) -> TrailResult<ProcessSample> {
        let inner = self.run.current.read().await;
        let mut previous = inner.cpu.lock().await;
        let metrics = inner.reading().await?.metrics(&mut previous)?;
        Ok(ProcessSample { process_id: None, metrics })
    }

    async fn logs(&self, request: &LogBackfillRequest) -> TrailResult<LogBackfillProviderPayload> {
        let inner = self.run.current.read().await;
        logs::read(&inner, request).await
    }

    async fn follow(&self) -> TrailResult<LogFollowProviderSubscription> {
        logs::follow(&self.run).await
    }

    async fn sources(&self) -> TrailResult<AppDataSourceListPayload> {
        let inner = self.run.current.read().await;
        data::sources(&inner).await
    }
    async fn content(&self, source: &str) -> TrailResult<AppDataContent> {
        let inner = self.run.current.read().await;
        data::content(&inner, source).await
    }
    async fn table(&self, request: &AppDataReadTableRequest) -> TrailResult<AppDataTablePage> {
        let inner = self.run.current.read().await;
        data::table(&inner, request).await
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[test]
    fn main_delay_is_a_signal_not_a_crash_or_a_rendered_frame() {
        let sample = Reading {
            elapsed_ms: 300,
            cpu_user_us: 200,
            cpu_system_us: 600,
            resident_bytes: 40,
            footprint_bytes: 23,
            main_state: "stalled".into(),
            main_delay_ms: 506,
        };
        let metrics = sample.metrics(&mut Default::default()).unwrap();
        assert_eq!(metrics.hang.unwrap().state, PerformanceHangState::Stale);
        assert_eq!(metrics.memory.unwrap().physical_footprint_bytes, Some(23));
        assert_eq!(metrics.resident_memory_bytes, Some(40));
        assert!(metrics.frames.is_none() && metrics.cpu_percent.is_none());
    }
}
