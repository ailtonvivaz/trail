//! The unified log as the logs tool.

use std::path::Path;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{
    LogBackfillLimits, LogBackfillProviderPayload, LogBackfillRequest, LogBackfillScope, LogFollowDrop,
    LogFollowDropReason, LogFollowLimits, LogFollowProviderEvent, LogFollowProviderSubscription, LogFollowRequest,
    LogsToolProvider,
};
use trail_ios_shared::{IosLogBackfillParser, IosLogFollowLine};
use trail_ios_toolchain::{SimulatorCommand, TailLineBounds, read_property_list};
use trail_logging::LogValue;
use trail_tools::ToolSessionContext;

use super::follow_subscription::{EmitterKind, provider_overflow, subscription};
use super::{ApplicationImage, IosSimulatorLogSourceEvent, LOG, LogFollowSourceDropReason, application_process_id};
use crate::IosSimulatorDiagnosticsProvider;

const SMALLEST_TIMEOUT: Duration = Duration::from_nanos(1);

#[async_trait]
impl LogsToolProvider<ToolSessionContext> for IosSimulatorDiagnosticsProvider {
    fn provider_id(&self) -> &str {
        Self::PROVIDER_ID
    }

    /// A finite unified-log read of the Session's Simulator.
    ///
    /// Application scope is all or nothing: without the app's current pid there is no predicate
    /// that means the app, so the read fails as `application_not_running` rather than covering the
    /// whole device.
    async fn read_log_backfill(
        &self,
        request: &LogBackfillRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<LogBackfillProviderPayload> {
        self.require_ios_simulator(context)?;
        let device_id = context.device_id();

        let lookback = format!("{}s", request.lookback_seconds);
        let mut arguments: Vec<String> = [
            "simctl",
            "spawn",
            device_id.native_identifier(),
            "log",
            "show",
            "--style",
            "ndjson",
            "--last",
            &lookback,
            "--info",
            "--debug",
        ]
        .map(str::to_owned)
        .into();
        if request.scope == LogBackfillScope::Application {
            let Some(application_id) = request.application_id.as_deref() else {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "Application-scoped log backfill requires an application identifier.",
                )
                .detail("field", "applicationId"));
            };
            let process_id = self.resolve_application_process_id(application_id, context).await?;
            arguments.extend(["--predicate".to_owned(), format!("processID == {process_id}")]);
        }

        let max_line_bytes = self.maximum_log_line_bytes();
        let tail = self
            .executor
            .run_tail_lines(
                SimulatorCommand::new(&self.configuration.xcrun_path, arguments)
                    .output_limit_bytes(LogBackfillLimits::MAXIMUM_AGGREGATE_RAW_BYTES),
                TailLineBounds {
                    max_lines: self.raw_tail_capacity(request),
                    max_line_bytes,
                    stderr_limit_bytes: self.policy.standard_error_limit_bytes.clamp(1, 64 * 1_024),
                },
                self.policy.log_backfill_timeout.max(SMALLEST_TIMEOUT),
            )
            .await
            .map_err(|error| native_read_error(&error, "log backfill", device_id))?;

        if !tail.termination.succeeded() {
            debug_native_failure("log backfill", device_id, &tail.standard_error);
            return Err(unreadable_logs(device_id));
        }
        if !tail.standard_error.is_empty() {
            debug_native_failure("log backfill diagnostic", device_id, &tail.standard_error);
        }
        Ok(IosLogBackfillParser::new().parse(
            &tail.retained_lines,
            request,
            max_line_bytes,
            i64::try_from(tail.discarded_line_count).unwrap_or(i64::MAX),
        ))
    }

    async fn follow_logs(
        &self,
        request: &LogFollowRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<LogFollowProviderSubscription> {
        self.require_ios_simulator(context)?;
        let device_id = context.device_id();

        // `--level info`: without it `log stream` drops `Logger.info`. Not `debug`: the live stream
        // carries debug lines the store never keeps (thousands a second of CFBundle strings and
        // User Defaults while an app launches or Trail reads its accessibility), and the follow
        // falls minutes behind them. Console.app leaves debug out by default too.
        let mut arguments: Vec<String> =
            ["simctl", "spawn", device_id.native_identifier(), "log", "stream", "--style", "ndjson", "--level", "info"]
                .map(str::to_owned)
                .into();
        if request.scope == LogBackfillScope::Application
            && let Some(application_id) = request.application_id.as_deref()
        {
            let process_id = self.resolve_application_process_id(application_id, context).await?;
            // The app's executable outlives a relaunch, its pid does not: following the image keeps
            // the follow on the app after it is relaunched. The pid is the fallback.
            let predicate = match self.application_image(application_id, context).await {
                Some(image) => image.predicate(),
                None => format!("processID == {process_id}"),
            };
            arguments.extend(["--predicate".to_owned(), predicate]);
        }

        let max_line_bytes = self.maximum_log_line_bytes();
        let source = self
            .log_follower
            .open(
                SimulatorCommand::new(&self.configuration.xcrun_path, arguments)
                    .output_limit_bytes(LogBackfillLimits::MAXIMUM_AGGREGATE_RAW_BYTES),
                max_line_bytes,
                LogFollowLimits::MAXIMUM_BUFFERED_EVENTS,
            )
            .await
            .map_err(|error| native_read_error(&error, "log follow", device_id))?;

        let device_id = device_id.clone();
        let kind = EmitterKind {
            overflow: provider_overflow,
            undeliverable: "The parsed log overflow could not be delivered.",
        };
        Ok(subscription(LogFollowLimits::MAXIMUM_BUFFERED_EVENTS, kind, move |mut emitter, stop| async move {
            let (mut events, close) = source.into_parts();
            let mapping = async {
                let parser = IosLogBackfillParser::new();
                while let Some(event) = events.next().await {
                    let dropped =
                        |count, reason| LogFollowDrop::new(count, reason).map(LogFollowProviderEvent::Dropped);
                    let mapped = match event? {
                        IosSimulatorLogSourceEvent::Line(raw) => match parser.parse_follow_line(&raw, max_line_bytes) {
                            IosLogFollowLine::Entry(entry) => LogFollowProviderEvent::Entry(*entry),
                            IosLogFollowLine::Ignored => continue,
                            IosLogFollowLine::Malformed => dropped(1, LogFollowDropReason::MalformedSourceLine)?,
                            IosLogFollowLine::Oversized => dropped(1, LogFollowDropReason::OversizedSourceLine)?,
                        },
                        IosSimulatorLogSourceEvent::Dropped { count, reason } => dropped(
                            count,
                            match reason {
                                LogFollowSourceDropReason::BufferOverflow => LogFollowDropReason::BufferOverflow,
                                LogFollowSourceDropReason::OversizedLine => LogFollowDropReason::OversizedSourceLine,
                            },
                        )?,
                    };
                    emitter.emit(mapped);
                }
                TrailResult::Ok(())
            };
            let outcome = tokio::select! {
                () = stop.cancelled() => Ok(()),
                outcome = mapping => outcome,
            };
            close().await;
            emitter.finish(outcome.err().map(|error| native_read_error(&error, "log follow", &device_id)));
        }))
    }
}

impl IosSimulatorDiagnosticsProvider {
    /// The app's bundle (`simctl get_app_container … app`) and its `CFBundleExecutable`; `None`,
    /// logged, when either cannot be read (the caller then follows the pid).
    pub(crate) async fn application_image(
        &self,
        application_id: &str,
        context: &ToolSessionContext,
    ) -> Option<ApplicationImage> {
        let device_id = context.device_id();
        let command = SimulatorCommand::new(
            &self.configuration.xcrun_path,
            ["simctl", "get_app_container", device_id.native_identifier(), application_id, "app"],
        )
        .output_limit_bytes(64 * 1_024);
        let result = match self.executor.run(command, self.policy.launchctl_timeout.max(SMALLEST_TIMEOUT)).await {
            Ok(result) => result,
            Err(error) => {
                LOG.debug(
                    "Could not read the app's executable; following its pid",
                    &[("cause", LogValue::error(&error))],
                );
                return None;
            }
        };
        let path = result.standard_output.trim();
        if !result.termination.succeeded() || path.is_empty() {
            debug_native_failure("application log image lookup", device_id, &result.standard_error);
            return None;
        }
        let bundle = Path::new(path);
        let Some(info) = read_property_list(&bundle.join("Info.plist")) else {
            LOG.debug("Could not read the app's executable; following its pid", &[]);
            return None;
        };
        let executable =
            info.get("CFBundleExecutable").and_then(plist::Value::as_string).filter(|name| !name.is_empty());
        let Some(executable) = executable else {
            LOG.debug("The app's Info.plist names no executable; following its pid", &[]);
            return None;
        };
        Some(ApplicationImage {
            bundle_directory: bundle.file_name()?.to_string_lossy().into_owned(),
            executable: executable.to_owned(),
        })
    }

    pub(crate) async fn resolve_application_process_id(
        &self,
        application_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<i64> {
        let device_id = context.device_id();
        let command = SimulatorCommand::new(
            &self.configuration.xcrun_path,
            ["simctl", "spawn", device_id.native_identifier(), "launchctl", "list"],
        )
        .output_limit_bytes(4 * 1_024 * 1_024);
        let result = self
            .executor
            .run(command, self.policy.launchctl_timeout.max(SMALLEST_TIMEOUT))
            .await
            .map_err(|error| native_read_error(&error, "application log target lookup", device_id))?;

        if !result.termination.succeeded() {
            debug_native_failure("application log target lookup", device_id, &result.standard_error);
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "Could not inspect applications in the iOS Simulator.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        }
        if !result.standard_error.is_empty() {
            debug_native_failure("application log target lookup diagnostic", device_id, &result.standard_error);
        }
        application_process_id(&result.standard_output, application_id).ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::ApplicationNotRunning,
                "The requested application is not running in the iOS Simulator.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str())
            .detail("scope", LogBackfillScope::Application.as_str())
            .detail("applicationId", application_id)
        })
    }

    fn raw_tail_capacity(&self, request: &LogBackfillRequest) -> usize {
        let maximum = crate::IosSimulatorToolsPolicy::MAXIMUM_RAW_LOG_TAIL_CAPACITY;
        // `log show --style ndjson` appends its own acquisition notice and a `{count,finished}`
        // control line. Two more raw slots keep them from evicting a real entry when the capacity
        // equals the entry limit.
        let control_slots = 2;
        let limit = usize::try_from(request.limit).unwrap_or(0);
        let minimum = if limit <= maximum - control_slots { limit + control_slots } else { maximum };
        minimum.max(self.policy.raw_log_tail_capacity.clamp(1, maximum))
    }

    pub(crate) fn maximum_log_line_bytes(&self) -> usize {
        self.policy.max_log_line_bytes.clamp(1, LogBackfillLimits::MAXIMUM_RAW_LINE_BYTES)
    }
}

fn unreadable_logs(device_id: &DeviceId) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not read logs from the iOS Simulator.")
        .retryable(true)
        .detail("deviceId", device_id.as_str())
}

/// A host failure as the caller sees it: the code that says what happened, never the host's words.
fn native_read_error(error: &TrailError, operation: &str, device_id: &DeviceId) -> TrailError {
    LOG.debug(
        "An iOS Simulator log operation failed",
        &[
            ("operation", LogValue::private(operation)),
            ("device", LogValue::public(device_id.clone())),
            ("cause", LogValue::error(error)),
        ],
    );
    match error.code {
        TrailErrorCode::Cancelled => {
            TrailError::new(TrailErrorCode::Cancelled, "Reading iOS Simulator logs was cancelled.")
                .detail("deviceId", device_id.as_str())
        }
        TrailErrorCode::Timeout => {
            TrailError::new(TrailErrorCode::Timeout, "Reading iOS Simulator logs exceeded its deadline.")
                .retryable(true)
                .detail("deviceId", device_id.as_str())
        }
        _ => unreadable_logs(device_id),
    }
}

fn debug_native_failure(operation: &str, device_id: &DeviceId, standard_error: &str) {
    LOG.debug(
        "An iOS Simulator log command failed",
        &[
            ("operation", LogValue::private(operation)),
            ("device", LogValue::public(device_id.clone())),
            ("stderr", LogValue::private(standard_error)),
        ],
    );
}
