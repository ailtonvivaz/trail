//! Sysmon and graphics samples as the model's metrics and diagnostics. Pure.

use trail_base::TrailResult;
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_diagnostics::{
    PerformanceDiskIOMetrics, PerformanceMemoryMetrics, PerformanceMetrics, PerformanceProcessMetrics,
};
use trail_ios_device_contracts::{IosDeviceGraphicsSample, IosDeviceSysmonProcess, IosDeviceSysmonSystem};

pub struct IosDevicePerformanceMapper;

impl IosDevicePerformanceMapper {
    pub fn metrics(process: &IosDeviceSysmonProcess) -> TrailResult<PerformanceMetrics> {
        let footprint = positive(process.phys_footprint_bytes);
        let virtual_bytes = positive(process.virtual_bytes);
        let memory = (footprint.is_some() || virtual_bytes.is_some())
            .then(|| {
                PerformanceMemoryMetrics {
                    physical_footprint_bytes: footprint,
                    virtual_memory_bytes: virtual_bytes,
                    ..Default::default()
                }
                .validated()
            })
            .transpose()?;
        let threads = process
            .thread_count
            .filter(|threads| *threads > 0)
            .map(|threads| PerformanceProcessMetrics { thread_count: Some(threads), ..Default::default() }.validated())
            .transpose()?;
        let disk_io = (process.disk_read_bytes.is_some() || process.disk_written_bytes.is_some())
            .then(|| {
                PerformanceDiskIOMetrics {
                    read_bytes: process.disk_read_bytes,
                    written_bytes: process.disk_written_bytes,
                    ..Default::default()
                }
                .validated()
            })
            .transpose()?;
        PerformanceMetrics {
            cpu_percent: process.cpu_usage.filter(|usage| usage.is_finite() && *usage >= 0.0),
            resident_memory_bytes: positive(process.resident_bytes),
            memory,
            process: threads,
            disk_io,
            ..Default::default()
        }
        .validated()
    }

    /// One diagnostic per kind of reading the device did not give, so a gap is told and never silent.
    pub fn missing_metric_diagnostics(process: &IosDeviceSysmonProcess) -> Vec<SafeDiagnostic> {
        let mut diagnostics = Vec::new();
        if process.cpu_usage.is_none() {
            diagnostics.push(missing("cpu", "The device did not report the CPU use of the process."));
        }
        if positive(process.phys_footprint_bytes).is_none() && positive(process.resident_bytes).is_none() {
            diagnostics.push(missing("memory", "The device did not report the memory of the process."));
        }
        if process.thread_count.is_none() {
            diagnostics.push(missing("threads", "The device did not report the thread count of the process."));
        }
        if process.disk_read_bytes.is_none() && process.disk_written_bytes.is_none() {
            diagnostics.push(missing("disk_io", "The device did not report the disk use of the process."));
        }
        diagnostics
    }

    pub fn graphics_diagnostic(sample: &IosDeviceGraphicsSample) -> SafeDiagnostic {
        let mut fields = Vec::new();
        if let Some(fps) = sample.fps {
            fields.push(DiagnosticField::new("framesPerSecond", format!("{fps:.1}")));
        }
        fields.push(DiagnosticField::new("gpuInUseBytes", sample.gpu_in_use_bytes.to_string()));
        fields.push(DiagnosticField::new("gpuAllocatedBytes", sample.gpu_allocated_bytes.to_string()));
        SafeDiagnostic::new(
            "ios_device_graphics_sample",
            "Frame rate and GPU memory of the whole device at the time of the sample.",
            fields,
        )
    }

    /// The device-wide CPU of a sysmontap sample, as a diagnostic (the metrics have no system-wide
    /// CPU field). `None` when the device left both counters out.
    pub fn system_diagnostic(system: &IosDeviceSysmonSystem) -> Option<SafeDiagnostic> {
        let load = system.cpu_total_load.filter(|load| load.is_finite() && *load >= 0.0);
        let mut fields = Vec::new();
        if let Some(load) = load {
            fields.push(DiagnosticField::new("cpuTotalLoad", format!("{load:.1}")));
        }
        if let Some(cpus) = system.enabled_cpus {
            fields.push(DiagnosticField::new("enabledCpus", cpus.to_string()));
        }
        (!fields.is_empty()).then(|| {
            SafeDiagnostic::new(
                "ios_device_system_sample",
                "Total CPU load of the whole device at the time of the sample.",
                fields,
            )
        })
    }
}

fn positive(value: Option<u64>) -> Option<u64> {
    value.filter(|value| *value > 0)
}

fn missing(metric: &str, message: &str) -> SafeDiagnostic {
    SafeDiagnostic::new(format!("ios_device_performance_{metric}_unavailable"), message, Vec::new())
}
