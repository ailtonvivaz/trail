use std::time::Duration;

use async_trait::async_trait;
use tokio::time::Instant;

use crate::native::{self, ProcessSnapshot};

const SAMPLING_WINDOW: Duration = Duration::from_millis(100);

#[derive(Debug, Clone, Default, PartialEq)]
pub struct IosProcessMeasurement {
    pub cpu_percent: f64,
    pub resident_memory_bytes: u64,
    pub physical_footprint_bytes: Option<u64>,
    pub peak_physical_footprint_bytes: Option<u64>,
    pub virtual_memory_bytes: Option<u64>,
    pub wired_memory_bytes: Option<u64>,
    pub thread_count: Option<i64>,
    pub running_thread_count: Option<i64>,
    pub file_descriptor_count: Option<i64>,
    pub disk_read_bytes: Option<u64>,
    pub disk_written_bytes: Option<u64>,
    pub disk_read_bytes_per_second: Option<f64>,
    pub disk_written_bytes_per_second: Option<f64>,
    pub open_socket_count: Option<i64>,
    pub established_connection_count: Option<i64>,
}

#[async_trait]
pub trait IosProcessSampling: Send + Sync {
    /// `None` when the process ended or cannot be observed.
    async fn sample(&self, process_id: i64) -> Option<IosProcessMeasurement>;
}

/// Two reads of the process counters, a short window apart.
#[derive(Debug, Clone, Copy, Default)]
pub struct LibprocIosProcessSampler;

#[async_trait]
impl IosProcessSampling for LibprocIosProcessSampler {
    async fn sample(&self, process_id: i64) -> Option<IosProcessMeasurement> {
        let first = snapshot(process_id).await?;
        let started = Instant::now();
        tokio::time::sleep(SAMPLING_WINDOW).await;
        let second = snapshot(process_id).await?;
        let elapsed = u64::try_from(started.elapsed().as_nanos()).unwrap_or(u64::MAX);
        if elapsed == 0 {
            return None;
        }
        let cpu_delta = second.cpu_nanoseconds.checked_sub(first.cpu_nanoseconds)?;
        let usage = second.resource_usage;
        let first_usage = first.resource_usage;
        let descriptors = second.file_descriptors;
        Some(IosProcessMeasurement {
            cpu_percent: cpu_delta as f64 / elapsed as f64 * 100.0,
            resident_memory_bytes: second.resident_memory_bytes,
            physical_footprint_bytes: usage.and_then(|usage| positive(usage.physical_footprint_bytes)),
            peak_physical_footprint_bytes: usage.and_then(|usage| positive(usage.peak_physical_footprint_bytes)),
            virtual_memory_bytes: Some(second.virtual_memory_bytes),
            wired_memory_bytes: usage.map(|usage| usage.wired_memory_bytes),
            thread_count: (second.thread_count > 0).then(|| i64::from(second.thread_count)),
            running_thread_count: (second.running_thread_count >= 0).then(|| i64::from(second.running_thread_count)),
            file_descriptor_count: descriptors.map(|descriptors| descriptors.count),
            disk_read_bytes: usage.map(|usage| usage.disk_read_bytes),
            disk_written_bytes: usage.map(|usage| usage.disk_written_bytes),
            disk_read_bytes_per_second: byte_rate(
                first_usage.map(|usage| usage.disk_read_bytes),
                usage.map(|usage| usage.disk_read_bytes),
                elapsed,
            ),
            disk_written_bytes_per_second: byte_rate(
                first_usage.map(|usage| usage.disk_written_bytes),
                usage.map(|usage| usage.disk_written_bytes),
                elapsed,
            ),
            open_socket_count: descriptors.and_then(|descriptors| descriptors.open_socket_count),
            established_connection_count: descriptors.and_then(|descriptors| descriptors.established_connection_count),
        })
    }
}

async fn snapshot(process_id: i64) -> Option<ProcessSnapshot> {
    let pid = i32::try_from(process_id).ok().filter(|pid| *pid > 0)?;
    match tokio::task::spawn_blocking(move || native::process_snapshot(pid)).await {
        Ok(snapshot) => snapshot,
        Err(error) => {
            trail_ios_toolchain::LOG
                .debug("Could not read a process", &[("cause", trail_logging::LogValue::error(&error))]);
            None
        }
    }
}

fn positive(value: u64) -> Option<u64> {
    (value > 0).then_some(value)
}

/// The rate between two readings of a counter; `None` unless it was read twice and did not go back.
pub fn byte_rate(first: Option<u64>, second: Option<u64>, elapsed_nanoseconds: u64) -> Option<f64> {
    let delta = second?.checked_sub(first?)?;
    (elapsed_nanoseconds > 0).then(|| delta as f64 * 1_000_000_000.0 / elapsed_nanoseconds as f64)
}
