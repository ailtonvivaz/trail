//! One bounded performance sample of an app's process.

use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use trail_android::{AndroidRunningInstance, AndroidShellCommand, AndroidShellWord};
use trail_base::TrailResult;
use trail_device::SafeDiagnostic;
use trail_diagnostics::{
    PerformanceDiskIOMetrics, PerformanceFrameMetrics, PerformanceMemoryMetrics, PerformanceMetrics, PerformanceNote,
    PerformanceProcessMetrics, PerformanceSample, PerformanceSampleRequest, PerformanceSamplingScope,
    PerformanceTargetSource, PerformanceToolProvider,
};
use trail_logging::LogValue;
use trail_tools::ToolSessionContext;

use super::{
    AndroidFrameMeasurement, AndroidMemoryMeasurement, AndroidPerformanceParsers, AndroidProcessPerformanceSnapshot,
};
use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform, OBSERVABILITY_LOG as LOG};

/// The time between the two reads of the process counters.
const SAMPLING_WINDOW: Duration = Duration::from_millis(100);

#[derive(Default)]
struct ProcessObservation {
    cpu_percent: Option<f64>,
    process: Option<PerformanceProcessMetrics>,
    disk_io: Option<PerformanceDiskIOMetrics>,
    diagnostics: Vec<SafeDiagnostic>,
}

struct Target {
    process_id: Option<i64>,
    application_id: Option<String>,
    source: PerformanceTargetSource,
    memory_target: String,
    note: Option<PerformanceNote>,
}

fn diagnostic(code: &str, message: &str) -> SafeDiagnostic {
    SafeDiagnostic::new(code, message, Vec::new())
}

fn serial(instance: &AndroidRunningInstance) -> Vec<String> {
    vec!["-s".to_owned(), instance.serial.clone()]
}

#[async_trait]
impl<P: AndroidToolsPlatform> PerformanceToolProvider<ToolSessionContext> for AndroidToolsBacking<P> {
    fn provider_id(&self) -> &str {
        self.id()
    }

    async fn sample_performance(
        &self,
        request: &PerformanceSampleRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<PerformanceSample> {
        self.validate(context)?;
        let scope = PerformanceSamplingScope::new(context, request);
        self.performance_sampling.sample(scope, self.collect_performance_sample(request, context)).await
    }
}

impl<P: AndroidToolsPlatform> AndroidToolsBacking<P> {
    async fn collect_performance_sample(
        &self,
        request: &PerformanceSampleRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<PerformanceSample> {
        let captured_at = SystemTime::now();
        let instance = self.require_instance(context).await?;
        let target = self.resolve_performance_target(request, &instance, context).await?;
        let Some(process_id) = target.process_id else {
            let mut sample = PerformanceSample::new(
                context,
                captured_at,
                target.application_id,
                None,
                PerformanceTargetSource::Unresolved,
                PerformanceMetrics::default(),
            );
            sample.note_code = Some(target.note.unwrap_or(PerformanceNote::NoApplicationSelected));
            sample.diagnostics = vec![diagnostic(
                "android_performance_target_unresolved",
                "No Android application process was available for performance sampling.",
            )];
            self.confirm_instance(&instance, context).await?;
            return Ok(sample);
        };

        let application_id = target.application_id.as_deref();
        let (process, memory, frames) = tokio::try_join!(
            self.sample_process(process_id, &instance, context),
            self.sample_memory(&target.memory_target, &instance, context),
            self.sample_frames(application_id, &instance, context),
        )?;

        let memory_metrics = if memory.is_empty() {
            None
        } else {
            Some(
                PerformanceMemoryMetrics {
                    total_pss_bytes: memory.total_pss_bytes,
                    java_heap_bytes: memory.java_heap_bytes,
                    native_heap_bytes: memory.native_heap_bytes,
                    graphics_bytes: memory.graphics_bytes,
                    code_bytes: memory.code_bytes,
                    stack_bytes: memory.stack_bytes,
                    system_bytes: memory.system_bytes,
                    ..PerformanceMemoryMetrics::default()
                }
                .validated()?,
            )
        };
        let frame_metrics = frames
            .map(|frame| {
                PerformanceFrameMetrics {
                    jank_percent: frame.jank_percent,
                    dropped_frame_count: frame.dropped_frame_count,
                    total_frame_count: Some(frame.total_frame_count),
                    p50_milliseconds: frame.p50_milliseconds,
                    p90_milliseconds: frame.p90_milliseconds,
                    p95_milliseconds: frame.p95_milliseconds,
                    p99_milliseconds: frame.p99_milliseconds,
                    ..PerformanceFrameMetrics::default()
                }
                .validated()
            })
            .transpose()?;
        let has_frames = frame_metrics.is_some();
        let metrics = PerformanceMetrics {
            cpu_percent: process.cpu_percent,
            resident_memory_bytes: memory.total_pss_bytes,
            memory: memory_metrics,
            process: process.process,
            disk_io: process.disk_io,
            frames: frame_metrics,
            ..PerformanceMetrics::default()
        }
        .validated()?;

        let note = match (metrics.cpu_percent, metrics.resident_memory_bytes) {
            (None, None) => Some(PerformanceNote::MetricsUnavailable),
            (Some(_), Some(_)) => None,
            _ => Some(PerformanceNote::MetricsPartial),
        };
        let mut diagnostics = process.diagnostics;
        if memory.is_empty() {
            diagnostics.push(diagnostic(
                "android_performance_memory_unavailable",
                "dumpsys meminfo did not provide process memory observations.",
            ));
        }
        if memory.total_pss_bytes.is_none() {
            diagnostics.push(diagnostic(
                "android_performance_resident_memory_unavailable",
                "dumpsys meminfo did not provide a TOTAL PSS observation.",
            ));
        }
        let breakdown = [
            memory.java_heap_bytes,
            memory.native_heap_bytes,
            memory.graphics_bytes,
            memory.code_bytes,
            memory.stack_bytes,
            memory.system_bytes,
        ];
        if !memory.is_empty() && breakdown.contains(&None) {
            diagnostics.push(diagnostic(
                "android_performance_memory_breakdown_partial",
                "dumpsys meminfo omitted one or more process memory categories.",
            ));
        }
        match frames {
            _ if !has_frames => diagnostics.push(if application_id.is_none() {
                diagnostic(
                    "android_performance_frames_require_application",
                    "Android frame timing requires an application identifier.",
                )
            } else {
                diagnostic(
                    "android_performance_frames_unavailable",
                    "dumpsys gfxinfo did not provide recent rendered frame observations.",
                )
            }),
            Some(frame) => {
                if frame.jank_percent.is_none() || frame.dropped_frame_count.is_none() {
                    diagnostics.push(diagnostic(
                        "android_performance_frame_jank_unavailable",
                        "dumpsys gfxinfo omitted jank or dropped-frame observations.",
                    ));
                }
                let percentiles =
                    [frame.p50_milliseconds, frame.p90_milliseconds, frame.p95_milliseconds, frame.p99_milliseconds];
                if percentiles.contains(&None) {
                    diagnostics.push(diagnostic(
                        "android_performance_frame_percentiles_unavailable",
                        "dumpsys gfxinfo omitted one or more frame-time percentiles.",
                    ));
                }
            }
            None => {}
        }
        diagnostics.push(diagnostic(
            "android_performance_network_unavailable",
            "The current Android native source cannot attribute network throughput or connections to this process reliably.",
        ));
        diagnostics.push(diagnostic(
            "android_performance_hang_unavailable",
            "The current Android provider has no authoritative main-thread hang probe.",
        ));
        let mut sample = PerformanceSample::new(
            context,
            captured_at,
            target.application_id,
            Some(process_id),
            target.source,
            metrics,
        );
        sample.note_code = note;
        sample.diagnostics = diagnostics;
        self.confirm_instance(&instance, context).await?;
        Ok(sample)
    }

    async fn resolve_performance_target(
        &self,
        request: &PerformanceSampleRequest,
        instance: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<Target> {
        let application_id = request.application_id.clone();
        if let Some(process_id) = request.process_id {
            return Ok(Target {
                process_id: Some(process_id),
                application_id,
                source: PerformanceTargetSource::ExplicitProcess,
                memory_target: process_id.to_string(),
                note: None,
            });
        }
        let unresolved = |application_id: Option<String>, note| Target {
            process_id: None,
            memory_target: application_id.clone().unwrap_or_default(),
            application_id,
            source: PerformanceTargetSource::Unresolved,
            note: Some(note),
        };
        let Some(application_id) = application_id else {
            return Ok(unresolved(None, PerformanceNote::NoApplicationSelected));
        };
        let Some(process_id) = self.resolve_application_pid(&application_id, instance, context).await? else {
            return Ok(unresolved(Some(application_id), PerformanceNote::ApplicationNotRunning));
        };
        Ok(Target {
            process_id: Some(process_id),
            memory_target: application_id.clone(),
            application_id: Some(application_id),
            source: PerformanceTargetSource::Application,
            note: None,
        })
    }

    async fn sample_process(
        &self,
        process_id: i64,
        instance: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<ProcessObservation> {
        let failed = |code, message| ProcessObservation {
            diagnostics: vec![diagnostic(code, message)],
            ..ProcessObservation::default()
        };
        let Some(first) = self.read_process_snapshot(process_id, instance, context).await? else {
            return Ok(failed(
                "android_performance_process_unavailable",
                "The Android process counters were unavailable or malformed.",
            ));
        };
        let started = self.clock.now();
        self.clock.sleep_for(SAMPLING_WINDOW).await;
        let Some(second) = self.read_process_snapshot(process_id, instance, context).await? else {
            return Ok(failed(
                "android_performance_process_ended",
                "The Android process ended during the bounded sampling window.",
            ));
        };
        let elapsed = self.clock.now().saturating_sub(started);

        let process = if second.thread_count.is_some() || second.file_descriptor_count.is_some() {
            Some(
                PerformanceProcessMetrics {
                    thread_count: second.thread_count,
                    file_descriptor_count: second.file_descriptor_count,
                    running_thread_count: None,
                }
                .validated()?,
            )
        } else {
            None
        };
        let read_rate =
            AndroidPerformanceParsers::bytes_per_second(first.disk_read_bytes, second.disk_read_bytes, elapsed);
        let write_rate =
            AndroidPerformanceParsers::bytes_per_second(first.disk_written_bytes, second.disk_written_bytes, elapsed);
        let disk_io = if second.disk_read_bytes.is_some() || second.disk_written_bytes.is_some() {
            Some(
                PerformanceDiskIOMetrics {
                    read_bytes: second.disk_read_bytes,
                    written_bytes: second.disk_written_bytes,
                    read_bytes_per_second: read_rate,
                    written_bytes_per_second: write_rate,
                }
                .validated()?,
            )
        } else {
            None
        };
        let cpu_percent = AndroidPerformanceParsers::cpu_percent(first.cpu, second.cpu);

        let mut diagnostics = Vec::new();
        if cpu_percent.is_none() {
            diagnostics.push(diagnostic(
                "android_performance_cpu_unavailable",
                "The Android process or system CPU counters did not form a monotonic delta.",
            ));
        }
        if second.file_descriptor_count.is_none() {
            diagnostics.push(diagnostic(
                "android_performance_file_descriptors_unavailable",
                "The Android process file descriptor directory was not readable.",
            ));
        }
        diagnostics.push(diagnostic(
            "android_performance_running_threads_unavailable",
            "The current Android process source does not distinguish running threads.",
        ));
        if process.is_none() {
            diagnostics.push(diagnostic(
                "android_performance_process_detail_unavailable",
                "The Android process did not expose thread or file descriptor observations.",
            ));
        }
        if disk_io.is_none() {
            diagnostics.push(diagnostic(
                "android_performance_disk_io_unavailable",
                "The Android process I/O counters were not readable.",
            ));
        } else if (second.disk_read_bytes.is_some() && read_rate.is_none())
            || (second.disk_written_bytes.is_some() && write_rate.is_none())
        {
            diagnostics.push(diagnostic(
                "android_performance_disk_io_rate_unavailable",
                "The Android process I/O counters did not form a monotonic rate delta.",
            ));
        }
        Ok(ProcessObservation { cpu_percent, process, disk_io, diagnostics })
    }

    async fn read_process_snapshot(
        &self,
        process_id: i64,
        instance: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<Option<AndroidProcessPerformanceSnapshot>> {
        let device_id = context.device_id();
        let mut arguments = serial(instance);
        arguments.push("shell".to_owned());
        arguments.push(format!(
            "cat /proc/{process_id}/stat; echo '@@@'; cat /proc/stat; echo '@@@'; cat /proc/{process_id}/status 2>/dev/null; echo '@@@'; ls /proc/{process_id}/fd 2>/dev/null | wc -l; echo '@@@'; cat /proc/{process_id}/io 2>/dev/null; true"
        ));
        let result = self.run_observability_adb(arguments, "performance.cpu", device_id, 512 * 1024).await?;
        let fields = || [("device", LogValue::public(device_id.clone())), ("pid", LogValue::id(process_id))];
        if !result.termination.succeeded() {
            let [device, pid] = fields();
            LOG.debug(
                "Android CPU snapshot command exited unsuccessfully.",
                &[device, pid, ("termination", LogValue::private(format_args!("{:?}", result.termination)))],
            );
            return Ok(None);
        }
        let snapshot = AndroidPerformanceParsers::process_snapshot(&result.standard_output);
        if snapshot.is_none() {
            LOG.debug("Android CPU snapshot output was unavailable or malformed.", &fields());
        }
        Ok(snapshot)
    }

    async fn sample_memory(
        &self,
        target: &str,
        instance: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<AndroidMemoryMeasurement> {
        let device_id = context.device_id();
        let mut arguments = serial(instance);
        arguments.extend(
            AndroidShellCommand::new(["dumpsys".into(), "meminfo".into(), AndroidShellWord::value(target)])
                .adb_arguments(),
        );
        let result = self.run_observability_adb(arguments, "performance.memory", device_id, 4 * 1024 * 1024).await?;
        if !result.termination.succeeded() {
            LOG.debug(
                "Android memory sampling command exited unsuccessfully.",
                &[
                    ("device", LogValue::public(device_id.clone())),
                    ("termination", LogValue::private(format_args!("{:?}", result.termination))),
                ],
            );
            return Ok(AndroidMemoryMeasurement::default());
        }
        let measurement = AndroidPerformanceParsers::memory(&result.standard_output);
        if measurement.is_empty() {
            LOG.debug(
                "Android memory sampling output omitted TOTAL PSS.",
                &[("device", LogValue::public(device_id.clone()))],
            );
        }
        Ok(measurement)
    }

    async fn sample_frames(
        &self,
        application_id: Option<&str>,
        instance: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<Option<AndroidFrameMeasurement>> {
        let Some(application_id) = application_id else { return Ok(None) };
        let device_id = context.device_id();
        let mut arguments = serial(instance);
        arguments.extend(
            AndroidShellCommand::new([
                "dumpsys".into(),
                "gfxinfo".into(),
                AndroidShellWord::value(application_id),
                "framestats".into(),
            ])
            .adb_arguments(),
        );
        let result = self.run_observability_adb(arguments, "performance.frames", device_id, 8 * 1_024 * 1_024).await?;
        if !result.termination.succeeded() {
            LOG.debug(
                "Android frame sampling command exited unsuccessfully.",
                &[
                    ("device", LogValue::public(device_id.clone())),
                    ("termination", LogValue::private(format_args!("{:?}", result.termination))),
                ],
            );
            return Ok(None);
        }
        Ok(AndroidPerformanceParsers::frames(&result.standard_output))
    }
}
