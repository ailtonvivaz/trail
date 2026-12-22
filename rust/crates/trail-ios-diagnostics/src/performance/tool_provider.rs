//! One bounded performance sample of an app's process.

use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::SafeDiagnostic;
use trail_diagnostics::{
    PerformanceDiskIOMetrics, PerformanceMemoryMetrics, PerformanceMetrics, PerformanceNetworkMetrics, PerformanceNote,
    PerformanceProcessMetrics, PerformanceSample, PerformanceSampleRequest, PerformanceSamplingScope,
    PerformanceTargetSource, PerformanceToolProvider,
};
use trail_ios_guest::FrontBoardLineParser;
use trail_ios_toolchain::SimulatorCommand;
use trail_logging::LogValue;
use trail_tools::ToolSessionContext;

use super::IosProcessMeasurement;
use crate::IosSimulatorDiagnosticsProvider;
use crate::logs::LOG;

struct Target {
    process_id: Option<i64>,
    application_id: Option<String>,
    source: PerformanceTargetSource,
    note: Option<PerformanceNote>,
}

fn diagnostic(code: &str, message: &str) -> SafeDiagnostic {
    SafeDiagnostic::new(code, message, Vec::new())
}

#[async_trait]
impl PerformanceToolProvider<ToolSessionContext> for IosSimulatorDiagnosticsProvider {
    fn provider_id(&self) -> &str {
        Self::PROVIDER_ID
    }

    async fn sample_performance(
        &self,
        request: &PerformanceSampleRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<PerformanceSample> {
        self.require_ios_simulator(context)?;
        let scope = PerformanceSamplingScope::new(context, request);
        self.performance_sampling.sample(scope, self.collect_performance_sample(request, context)).await
    }
}

impl IosSimulatorDiagnosticsProvider {
    async fn collect_performance_sample(
        &self,
        request: &PerformanceSampleRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<PerformanceSample> {
        let target = self.resolve_performance_target(request, context).await?;
        let sample = |application_id, process_id, source, metrics| {
            PerformanceSample::new(context, SystemTime::now(), application_id, process_id, source, metrics)
        };
        let Some(process_id) = target.process_id else {
            let mut unresolved =
                sample(target.application_id, None, PerformanceTargetSource::Unresolved, PerformanceMetrics::default());
            unresolved.note_code = Some(target.note.unwrap_or(PerformanceNote::NoForegroundProcess));
            unresolved.diagnostics = vec![diagnostic(
                "ios_performance_target_unresolved",
                "No iOS Simulator process was available for performance sampling.",
            )];
            return Ok(unresolved);
        };

        let Some(measurement) = self.process_sampler.sample(process_id).await else {
            let mut missing =
                sample(target.application_id, Some(process_id), target.source, PerformanceMetrics::default());
            missing.note_code = Some(PerformanceNote::ProcessUnavailable);
            missing.diagnostics = vec![diagnostic(
                "ios_performance_process_unavailable",
                "The resolved process ended or libproc could not observe it.",
            )];
            return Ok(missing);
        };
        let (metrics, diagnostics) = observations(&measurement)?;
        let mut observed = sample(target.application_id, Some(process_id), target.source, metrics);
        observed.diagnostics = diagnostics;
        Ok(observed)
    }

    async fn resolve_performance_target(
        &self,
        request: &PerformanceSampleRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<Target> {
        let application_id = request.application_id.clone();
        if let Some(process_id) = request.process_id {
            return Ok(Target {
                process_id: Some(process_id),
                application_id,
                source: PerformanceTargetSource::ExplicitProcess,
                note: None,
            });
        }
        let device_id = context.device_id();
        if let Some(bundle) = application_id.as_deref() {
            return match self.resolve_application_process_id(bundle, context).await {
                Ok(process_id) => Ok(Target {
                    process_id: Some(process_id),
                    application_id,
                    source: PerformanceTargetSource::Application,
                    note: None,
                }),
                Err(error) if error.code == TrailErrorCode::ApplicationNotRunning => {
                    LOG.debug(
                        "Could not resolve the performance bundle",
                        &[
                            ("app", LogValue::hash(bundle)),
                            ("device", LogValue::public(device_id.clone())),
                            ("cause", LogValue::error(&error)),
                        ],
                    );
                    Ok(Target {
                        process_id: None,
                        application_id,
                        source: PerformanceTargetSource::Unresolved,
                        note: Some(PerformanceNote::ApplicationNotRunning),
                    })
                }
                Err(error) => Err(error),
            };
        }

        let command = SimulatorCommand::new(
            &self.configuration.xcrun_path,
            [
                "simctl",
                "spawn",
                device_id.native_identifier(),
                "log",
                "show",
                "--last",
                "10m",
                "--style",
                "compact",
                "--predicate",
                FrontBoardLineParser::LOG_PREDICATE,
            ],
        )
        .output_limit_bytes(16 * 1_024 * 1_024);
        let timeout = self.policy.log_backfill_timeout.max(Duration::from_nanos(1));
        let result = self.executor.run(command, timeout).await?;
        if !result.termination.succeeded() {
            LOG.debug(
                "FrontBoard history exited unsuccessfully",
                &[
                    ("device", LogValue::public(device_id.clone())),
                    ("stderr", LogValue::private(&result.standard_error)),
                ],
            );
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "Could not inspect foreground applications in the iOS Simulator.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        }
        let lines: Vec<&str> = result
            .standard_output
            .split(['\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}'])
            .filter(|line| !line.is_empty())
            .collect();
        Ok(match FrontBoardLineParser::foreground_process(&lines) {
            Some(foreground) => Target {
                process_id: Some(foreground.process_id),
                application_id: Some(foreground.application_id),
                source: PerformanceTargetSource::Foreground,
                note: None,
            },
            None => Target {
                process_id: None,
                application_id: None,
                source: PerformanceTargetSource::Unresolved,
                note: Some(PerformanceNote::NoForegroundProcess),
            },
        })
    }
}

/// The metrics a measurement supports, and why the others are absent.
fn observations(measurement: &IosProcessMeasurement) -> TrailResult<(PerformanceMetrics, Vec<SafeDiagnostic>)> {
    let m = measurement;
    let memory = (m.physical_footprint_bytes.is_some()
        || m.peak_physical_footprint_bytes.is_some()
        || m.virtual_memory_bytes.is_some()
        || m.wired_memory_bytes.is_some())
    .then(|| {
        PerformanceMemoryMetrics {
            physical_footprint_bytes: m.physical_footprint_bytes,
            peak_physical_footprint_bytes: m.peak_physical_footprint_bytes,
            virtual_memory_bytes: m.virtual_memory_bytes,
            wired_memory_bytes: m.wired_memory_bytes,
            ..PerformanceMemoryMetrics::default()
        }
        .validated()
    })
    .transpose()?;
    let process = (m.thread_count.is_some() || m.running_thread_count.is_some() || m.file_descriptor_count.is_some())
        .then(|| {
            PerformanceProcessMetrics {
                thread_count: m.thread_count,
                running_thread_count: m.running_thread_count,
                file_descriptor_count: m.file_descriptor_count,
            }
            .validated()
        })
        .transpose()?;
    let disk_io = (m.disk_read_bytes.is_some()
        || m.disk_written_bytes.is_some()
        || m.disk_read_bytes_per_second.is_some()
        || m.disk_written_bytes_per_second.is_some())
    .then(|| {
        PerformanceDiskIOMetrics {
            read_bytes: m.disk_read_bytes,
            written_bytes: m.disk_written_bytes,
            read_bytes_per_second: m.disk_read_bytes_per_second,
            written_bytes_per_second: m.disk_written_bytes_per_second,
        }
        .validated()
    })
    .transpose()?;
    let network = (m.open_socket_count.is_some() || m.established_connection_count.is_some())
        .then(|| {
            PerformanceNetworkMetrics {
                open_socket_count: m.open_socket_count,
                established_connection_count: m.established_connection_count,
                ..PerformanceNetworkMetrics::default()
            }
            .validated()
        })
        .transpose()?;

    let mut diagnostics = vec![
        diagnostic(
            "ios_performance_network_throughput_unavailable",
            "libproc does not expose trustworthy per-process network byte throughput.",
        ),
        diagnostic(
            "ios_performance_frames_unavailable",
            "The current iOS Simulator provider has no app-scoped frame timing source.",
        ),
        diagnostic(
            "ios_performance_hang_unavailable",
            "The current iOS Simulator provider has no authoritative main-thread hang probe.",
        ),
    ];
    if m.physical_footprint_bytes.is_none() {
        diagnostics.push(diagnostic(
            "ios_performance_memory_footprint_unavailable",
            "libproc resource usage did not provide a physical memory footprint.",
        ));
    }
    if disk_io.is_none() {
        diagnostics.push(diagnostic(
            "ios_performance_disk_io_unavailable",
            "libproc resource usage did not provide process disk I/O counters.",
        ));
    } else if (m.disk_read_bytes.is_some() && m.disk_read_bytes_per_second.is_none())
        || (m.disk_written_bytes.is_some() && m.disk_written_bytes_per_second.is_none())
    {
        diagnostics.push(diagnostic(
            "ios_performance_disk_io_rate_unavailable",
            "libproc disk I/O counters did not form a monotonic rate delta.",
        ));
    }
    if m.file_descriptor_count.is_none() {
        diagnostics.push(diagnostic(
            "ios_performance_file_descriptors_unavailable",
            "libproc did not allow the process file descriptor table to be read.",
        ));
    }
    if m.thread_count.is_none() || m.running_thread_count.is_none() {
        diagnostics.push(diagnostic(
            "ios_performance_threads_unavailable",
            "libproc omitted total or running thread observations.",
        ));
    }
    if network.is_none() {
        diagnostics.push(diagnostic(
            "ios_performance_connections_unavailable",
            "libproc did not provide a complete process network socket observation.",
        ));
    }
    if process.is_none() {
        diagnostics.push(diagnostic(
            "ios_performance_process_detail_unavailable",
            "libproc did not provide thread or file descriptor observations.",
        ));
    }
    let metrics = PerformanceMetrics {
        cpu_percent: Some(m.cpu_percent),
        resident_memory_bytes: Some(m.resident_memory_bytes),
        memory,
        process,
        disk_io,
        network,
        ..PerformanceMetrics::default()
    }
    .validated()?;
    Ok((metrics, diagnostics))
}
