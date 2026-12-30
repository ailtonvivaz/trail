//! The process behind one authenticated control port supplies its own counters.
#[cfg(unix)]
pub(super) mod data;
pub(super) mod logs;
pub(super) mod network;

use crate::{Control, surface};
use async_trait::async_trait;
use std::time::Duration;
use trail_base::{EventStream, TrailResult};
use trail_diagnostics::{
    AppDataContent, AppDataReadTableRequest, AppDataSourceListPayload, AppDataTablePage, LogBackfillProviderPayload,
    LogBackfillRequest, LogFollowProviderSubscription, PerformanceMemoryMetrics, PerformanceMetrics,
};
use trail_instance::{CpuTime, Inspection, ProcessSample, invalid_reply};

fn process_sample(stats: &str, pid: u32, time: Duration, cpu: &mut CpuTime) -> TrailResult<ProcessSample> {
    if surface::field(stats, "pid")? != pid.to_string() {
        return Err(invalid_reply("android_process_changed"));
    }
    let value = |key| -> TrailResult<Option<u64>> {
        match surface::field(stats, key)? {
            "-1" => Ok(None),
            text => text.parse::<u64>().map(Some).map_err(|_| invalid_reply("android_counter")),
        }
    };
    let bytes = |key| -> TrailResult<Option<u64>> {
        value(key)?.map(|v| v.checked_mul(1024 * 1024).ok_or_else(|| invalid_reply("android_counter"))).transpose()
    };
    let footprint = bytes("footprintMb")?;
    let heap = bytes("heapUsedMb")?;
    let elapsed_cpu = value("cpuMs")?;
    let metrics = PerformanceMetrics {
        cpu_percent: elapsed_cpu.and_then(|ms| cpu.percent(time, Duration::from_millis(ms))),
        // The macOS launcher reports physical footprint. The Linux launcher reports RSS.
        resident_memory_bytes: if cfg!(target_os = "linux") { footprint } else { None },
        memory: Some(PerformanceMemoryMetrics {
            physical_footprint_bytes: if cfg!(target_os = "macos") { footprint } else { None },
            java_heap_bytes: heap,
            ..Default::default()
        }),
        ..Default::default()
    };
    Ok(ProcessSample { process_id: Some(pid.into()), metrics })
}

#[async_trait]
impl Inspection for Control {
    async fn traffic(&self, sink: trail_tools::AppTrafficSink) -> TrailResult<trail_tools::AppTrafficReader> {
        network::open(self, sink).await
    }

    async fn sample(&self) -> TrailResult<ProcessSample> {
        let mut cpu = self.cpu.lock().await;
        let stats = self.exchange(async |channel| channel.command("stats").await).await?;
        let pid = self.running.journal.process()?.pid;
        process_sample(&stats, pid, Duration::from_nanos(self.clock.now()), &mut cpu)
    }

    async fn logs(&self, request: &LogBackfillRequest) -> TrailResult<LogBackfillProviderPayload> {
        Ok(self.running.logs.read(request).await)
    }
    async fn follow(&self) -> TrailResult<LogFollowProviderSubscription> {
        Ok(self.running.logs.follow(self.running.ended.clone()))
    }

    #[cfg(unix)]
    async fn sources(&self) -> TrailResult<AppDataSourceListPayload> {
        self.app_reader()?.list_sources().await
    }
    #[cfg(unix)]
    async fn content(&self, source: &str) -> TrailResult<AppDataContent> {
        self.app_reader()?.read_content(source).await
    }
    #[cfg(unix)]
    async fn table(&self, request: &AppDataReadTableRequest) -> TrailResult<AppDataTablePage> {
        self.app_reader()?
            .read_table(&request.source_id, &request.table, request.offset, request.limit, request.include_internal)
            .await
    }
    #[cfg(unix)]
    fn data_changes(&self) -> TrailResult<Option<EventStream<()>>> {
        self.observe_data()
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    #[test]
    fn only_the_child_can_supply_cpu_and_heap_usage() {
        let record = "frames=45 heapUsedMb=4 footprintMb=7 cpuMs=102 pid=42 data=private";
        let mut cpu = CpuTime::default();
        assert!(process_sample(record, 43, Duration::ZERO, &mut cpu).is_err());
        let first = process_sample(record, 42, Duration::ZERO, &mut cpu).unwrap();
        assert_eq!(first.metrics.memory.unwrap().java_heap_bytes, Some(4 * 1024 * 1024));
        assert_eq!(first.metrics.cpu_percent, None);
        assert_eq!(
            process_sample(&record.replace("cpuMs=102", "cpuMs=152"), 42, Duration::from_millis(100), &mut cpu)
                .unwrap()
                .metrics
                .cpu_percent,
            Some(50.0)
        );
        assert!(process_sample(&format!("{record} pid=43"), 42, Duration::ZERO, &mut cpu).is_err());
    }
}
