//! `logcat` as the logs tool: a finite read and a live follow.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::Mutex;
use tokio::task::JoinHandle;
use trail_android::command::{AndroidCommand, CommandResult};
use trail_android::{
    AndroidLogLineSource, AndroidLogSourceDropReason, AndroidLogSourceEvent, AndroidRunningInstance,
    AndroidShellCommand, AndroidShellWord,
};
use trail_base::{Buffering, DeviceId, EventSender, TrailError, TrailErrorCode, TrailResult, Yielded, event_stream};
use trail_diagnostics::{
    LogBackfillLimits, LogBackfillProviderPayload, LogBackfillRequest, LogBackfillScope, LogFollowDrop,
    LogFollowDropReason, LogFollowLimits, LogFollowProviderEvent, LogFollowProviderSubscription, LogFollowRequest,
    LogsToolProvider, Subscription,
};
use trail_logging::LogValue;
use trail_tools::ToolSessionContext;

use super::{AndroidLogBackfillParser, AndroidLogFollowLine, AndroidLogcatTime};
use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform, OBSERVABILITY_LOG as LOG};
use crate::text::utf8_prefix;

/// How often the follow's boot fence re-reads the instance with no device-list change: only the net
/// under adb tracking, which may be away.
const LOG_FOLLOW_FENCE_SAFETY_INTERVAL: Duration = Duration::from_secs(30);

fn head(text: &str, bytes: usize) -> &str {
    if text.len() <= bytes { text } else { utf8_prefix(text.as_bytes(), bytes).unwrap_or("") }
}

fn shell(instance: &AndroidRunningInstance, words: Vec<AndroidShellWord>) -> Vec<String> {
    let mut arguments = vec!["-s".to_owned(), instance.serial.clone()];
    arguments.extend(AndroidShellCommand::new(words).adb_arguments());
    arguments
}

fn adb(instance: &AndroidRunningInstance, arguments: &[&str]) -> Vec<String> {
    ["-s", instance.serial.as_str()].iter().chain(arguments).map(|word| (*word).to_owned()).collect()
}

#[async_trait]
impl<P: AndroidToolsPlatform> LogsToolProvider<ToolSessionContext> for AndroidToolsBacking<P> {
    fn provider_id(&self) -> &str {
        self.id()
    }

    async fn read_log_backfill(
        &self,
        request: &LogBackfillRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<LogBackfillProviderPayload> {
        self.validate(context)?;
        let instance = self.require_instance(context).await?;
        let device_id = context.device_id();

        let mut arguments = adb(&instance, &["logcat", "-d", "-v", "threadtime"]);
        if request.scope == LogBackfillScope::Application {
            let process_id = self.scoped_process_id(request.application_id.as_deref(), &instance, context).await?;
            arguments.push(format!("--pid={}", process_id.1));
        }
        let cutoff = self.resolve_logcat_cutoff(request.lookback_seconds, &instance, context).await?;
        // `logcat -t <epoch>` is the device-native time fence. The public entry limit remains a
        // separate post-parse bound so headers and continuation lines do not consume result slots.
        arguments.extend(["-t".to_owned(), cutoff]);

        let result = self
            .run_observability_adb(
                arguments,
                "logs.backfill",
                device_id,
                LogBackfillLimits::MAXIMUM_AGGREGATE_RAW_BYTES,
            )
            .await?;
        if !result.termination.succeeded() {
            debug_native_termination("logs.backfill", &result, device_id);
            return Err(Self::native_observability_failure("logs.backfill", device_id));
        }
        if !result.standard_error.is_empty() {
            LOG.debug(
                "Android log backfill completed with a native diagnostic.",
                &[
                    ("device", LogValue::public(device_id.clone())),
                    ("stderr", LogValue::private(head(&result.standard_error, 4096))),
                ],
            );
        }
        let payload = AndroidLogBackfillParser.parse(&result.standard_output, request);
        self.confirm_instance(&instance, context).await?;
        Ok(payload)
    }

    async fn follow_logs(
        &self,
        request: &LogFollowRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<LogFollowProviderSubscription> {
        self.validate(context)?;
        let instance = self.require_instance(context).await?;

        let mut arguments = adb(&instance, &["logcat", "-v", "threadtime", "-T", "1"]);
        if request.scope == LogBackfillScope::Application {
            let (_, process_id) = self.scoped_process_id(request.application_id.as_deref(), &instance, context).await?;
            // The app's uid outlives a relaunch, its pid does not: following by uid keeps the
            // follow on the app after it is relaunched. The pid is the fallback.
            match self.resolve_process_uid(process_id, &instance, context).await? {
                Some(user_id) => arguments.push(format!("--uid={user_id}")),
                None => arguments.push(format!("--pid={process_id}")),
            }
        }
        let Some(adb_path) = &self.adb_executable_path else {
            return Err(Self::native_observability_failure("logs.follow", context.device_id()));
        };
        let mut command = AndroidCommand::new(adb_path, arguments);
        command.output_limit_bytes = LogBackfillLimits::MAXIMUM_AGGREGATE_RAW_BYTES;
        let source = self
            .log_follower
            .open(command, LogBackfillLimits::MAXIMUM_RAW_LINE_BYTES, LogFollowLimits::MAXIMUM_BUFFERED_EVENTS)
            .await?;

        let (tools, owned) = (self.clone(), context.clone());
        let fence = async move {
            tools.monitor_log_follow_boot_fence(&instance, &owned, LOG_FOLLOW_FENCE_SAFETY_INTERVAL).await
        };
        Ok(make_log_follow_subscription(source, context.device_id().clone(), fence))
    }
}

impl<P: AndroidToolsPlatform> AndroidToolsBacking<P> {
    /// The running process of the application a request is scoped to.
    async fn scoped_process_id(
        &self,
        application_id: Option<&str>,
        instance: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<(String, i64)> {
        let Some(application_id) = application_id else {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Application-scoped Android logs require an application identifier.",
            )
            .detail("field", "applicationId"));
        };
        match self.resolve_application_pid(application_id, instance, context).await? {
            Some(process_id) => Ok((application_id.to_owned(), process_id)),
            None => Err(TrailError::new(
                TrailErrorCode::ApplicationNotRunning,
                "The requested application is not running on the Android device.",
            )
            .retryable(true)
            .detail("deviceId", context.device_id().as_str())
            .detail("applicationId", application_id)),
        }
    }

    /// Re-confirms the instance on every device-list change, and every `safety_interval` without
    /// one, until it fails or the follow that owns it drops it.
    pub(crate) async fn monitor_log_follow_boot_fence(
        &self,
        instance: &AndroidRunningInstance,
        context: &ToolSessionContext,
        safety_interval: Duration,
    ) -> TrailResult<()> {
        let mut changes = (self.device_changes)();
        loop {
            self.confirm_instance(instance, context).await?;
            let changed = async {
                if changes.next().await.is_none() {
                    // No signal left (the adb server went away): the safety interval is what is left.
                    std::future::pending::<()>().await;
                }
            };
            tokio::select! {
                () = changed => {}
                () = self.clock.sleep_for(safety_interval) => {}
            }
            // Changes that arrived together ask for one check.
            while changes.try_next().is_some() {}
        }
    }

    pub(crate) async fn resolve_application_pid(
        &self,
        application_id: &str,
        instance: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<Option<i64>> {
        let device_id = context.device_id();
        let result = self
            .run_observability_adb(
                shell(instance, vec!["pidof".into(), AndroidShellWord::value(application_id)]),
                "application.pid",
                device_id,
                64 * 1024,
            )
            .await?;
        let app = || LogValue::hash(application_id);
        if !result.termination.succeeded() {
            if !result.standard_error.is_empty() {
                LOG.debug(
                    "Android application PID lookup failed natively.",
                    &[
                        ("device", LogValue::public(device_id.clone())),
                        ("app", app()),
                        ("stderr", LogValue::private(head(&result.standard_error, 4096))),
                    ],
                );
                return Err(Self::native_observability_failure("application.pid", device_id));
            }
            LOG.debug(
                "Android application PID lookup found no running process.",
                &[("device", LogValue::public(device_id.clone())), ("app", app())],
            );
            return Ok(None);
        }
        let process_id = result
            .standard_output
            .split_whitespace()
            .next()
            .and_then(|first| first.parse::<i64>().ok())
            .filter(|process_id| *process_id > 0);
        if process_id.is_none() {
            LOG.debug(
                "Android application PID lookup returned no positive PID.",
                &[("device", LogValue::public(device_id.clone())), ("app", app())],
            );
        }
        Ok(process_id)
    }

    /// The uid of a running process (`/proc/<pid>` belongs to it), or `None` when it cannot be read
    /// or logcat cannot follow by uid (`--uid` exists from Android 12, API 31).
    async fn resolve_process_uid(
        &self,
        process_id: i64,
        instance: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<Option<i64>> {
        if !self.logcat_follows_by_uid(instance, context).await {
            return Ok(None);
        }
        let device_id = context.device_id();
        let words =
            vec!["stat".into(), "-c".into(), "%u".into(), AndroidShellWord::value(format!("/proc/{process_id}"))];
        let result =
            match self.run_observability_adb(shell(instance, words), "application.uid", device_id, 4 * 1024).await {
                Ok(result) => result,
                Err(error) => {
                    LOG.debug(
                        "Android application uid lookup could not run; following by pid.",
                        &[("device", LogValue::public(device_id.clone())), ("cause", LogValue::error(&error))],
                    );
                    return Ok(None);
                }
            };
        let user_id = result.standard_output.trim().parse::<i64>().ok().filter(|user_id| *user_id > 0);
        if !result.termination.succeeded() || user_id.is_none() {
            LOG.debug(
                "Android application uid lookup failed; following by pid.",
                &[
                    ("device", LogValue::public(device_id.clone())),
                    ("stderr", LogValue::private(head(&result.standard_error, 1024))),
                ],
            );
            return Ok(None);
        }
        Ok(user_id)
    }

    async fn logcat_follows_by_uid(&self, instance: &AndroidRunningInstance, context: &ToolSessionContext) -> bool {
        let device_id = context.device_id();
        let arguments = adb(instance, &["shell", "getprop", "ro.build.version.sdk"]);
        let result = match self.run_observability_adb(arguments, "logs.sdk", device_id, 1024).await {
            Ok(result) => result,
            Err(error) => {
                LOG.debug(
                    "Android SDK level lookup could not run; following by pid.",
                    &[("device", LogValue::public(device_id.clone())), ("cause", LogValue::error(&error))],
                );
                return false;
            }
        };
        let level = result.standard_output.trim().parse::<i64>().ok();
        let Some(level) = level.filter(|_| result.termination.succeeded()) else {
            LOG.debug(
                "Android SDK level lookup failed; following by pid.",
                &[("device", LogValue::public(device_id.clone()))],
            );
            return false;
        };
        if level < 31 {
            LOG.debug(
                "Android logcat before API 31 has no --uid; following by pid.",
                &[("device", LogValue::public(device_id.clone())), ("sdk", LogValue::public(level))],
            );
            return false;
        }
        true
    }

    async fn resolve_logcat_cutoff(
        &self,
        lookback_seconds: i64,
        instance: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<String> {
        let device_id = context.device_id();
        let arguments = adb(instance, &["shell", "date", "+%s.%3N"]);
        let result = self.run_observability_adb(arguments, "logs.clock", device_id, 64 * 1024).await?;
        if !result.termination.succeeded() {
            debug_native_termination("logs.clock", &result, device_id);
            return Err(Self::native_observability_failure("logs.clock", device_id));
        }
        let Some(cutoff) = AndroidLogcatTime::cutoff_epoch(&result.standard_output, lookback_seconds) else {
            LOG.debug(
                "Android guest clock did not provide the epoch precision required by logcat.",
                &[("device", LogValue::public(device_id.clone())), ("lookback.s", LogValue::public(lookback_seconds))],
            );
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Android cannot represent the requested log lookback window.",
            )
            .detail("deviceId", device_id.as_str())
            .detail("operation", "logs.backfill")
            .detail("lookbackSeconds", lookback_seconds.to_string()));
        };
        if !result.standard_error.is_empty() {
            LOG.debug(
                "Android guest clock completed with a native diagnostic.",
                &[
                    ("device", LogValue::public(device_id.clone())),
                    ("stderr", LogValue::private(head(&result.standard_error, 4096))),
                ],
            );
        }
        Ok(cutoff)
    }
}

fn debug_native_termination(operation: &str, result: &CommandResult, device_id: &DeviceId) {
    LOG.debug(
        "Android observability command exited unsuccessfully.",
        &[
            ("device", LogValue::public(device_id.clone())),
            ("operation", LogValue::private(operation)),
            ("termination", LogValue::private(format_args!("{:?}", result.termination))),
            ("stderr", LogValue::private(head(&result.standard_error, 4096))),
        ],
    );
}

/// Maps the source's lines to provider events while `boot_fence` watches that they still come from
/// the same instance.
pub(crate) fn make_log_follow_subscription(
    mut source: AndroidLogLineSource,
    device_id: DeviceId,
    boot_fence: impl Future<Output = TrailResult<()>> + Send + 'static,
) -> LogFollowProviderSubscription {
    let (sender, events) = event_stream(Buffering::Oldest(LogFollowLimits::MAXIMUM_BUFFERED_EVENTS));
    let closer = source.closer();
    let output = sender.clone();
    let task = tokio::spawn(async move {
        let mut emitter = AndroidLogProviderEmitter::new(output);
        let lines = async {
            while let Some(event) = source.events.next().await? {
                emitter.map(event)?;
            }
            TrailResult::Ok(())
        };
        let outcome = tokio::select! {
            outcome = lines => outcome,
            fence = boot_fence => match fence {
                Ok(()) => Ok(()),
                Err(error) => {
                    // Closing the owned source reaps adb before the typed fence error is
                    // published to the consumer.
                    source.close().await;
                    Err(error)
                }
            },
        };
        if let Err(error) = &outcome {
            LOG.debug(
                "Android log follow mapping failed.",
                &[("device", LogValue::public(device_id.clone())), ("cause", LogValue::error(error))],
            );
        }
        source.close().await;
        emitter.finish(outcome.err());
    });
    let state = Arc::new(FollowState { closer, task: Mutex::new(Some(task)) });
    let cancelled = state.clone();
    let runtime = tokio::runtime::Handle::current();
    sender.on_termination(move |termination| {
        if termination == trail_base::Termination::Cancelled {
            runtime.spawn(async move { cancelled.close().await });
        }
    });
    Subscription::new(events, move || {
        let state = state.clone();
        async move { state.close().await }
    })
}

struct FollowState {
    closer: Arc<dyn trail_android::AndroidLogSourceClosing>,
    task: Mutex<Option<JoinHandle<()>>>,
}

impl FollowState {
    async fn close(&self) {
        // Held while waiting, so a second close returns only once the source is gone too.
        let mut task = self.task.lock().await;
        let running = task.take();
        if let Some(running) = &running {
            running.abort();
        }
        self.closer.close().await;
        if let Some(running) = running
            && let Err(error) = running.await
            && !error.is_cancelled()
        {
            LOG.debug("Android log follow mapping failed.", &[("cause", LogValue::error(&error))]);
        }
    }
}

/// Publishes provider events into a bounded stream, counting what the bound gave up and saying so
/// as soon as there is room again.
pub(crate) struct AndroidLogProviderEmitter {
    sender: EventSender<TrailResult<LogFollowProviderEvent>>,
    pending_overflow: i64,
    terminated: bool,
}

impl AndroidLogProviderEmitter {
    pub(crate) fn new(sender: EventSender<TrailResult<LogFollowProviderEvent>>) -> Self {
        Self { sender, pending_overflow: 0, terminated: false }
    }

    fn map(&mut self, event: AndroidLogSourceEvent) -> TrailResult<()> {
        let dropped = |count, reason| LogFollowDrop::new(count, reason).map(LogFollowProviderEvent::Dropped);
        let mapped = match event {
            AndroidLogSourceEvent::Line(line) => {
                match AndroidLogBackfillParser.parse_follow_line(&line, LogBackfillLimits::MAXIMUM_RAW_LINE_BYTES) {
                    AndroidLogFollowLine::Entry(entry) => LogFollowProviderEvent::Entry(*entry),
                    AndroidLogFollowLine::Ignored => return Ok(()),
                    AndroidLogFollowLine::Malformed => dropped(1, LogFollowDropReason::MalformedSourceLine)?,
                    AndroidLogFollowLine::Oversized => dropped(1, LogFollowDropReason::OversizedSourceLine)?,
                }
            }
            AndroidLogSourceEvent::Dropped { count, reason } => dropped(
                i64::try_from(count).unwrap_or(i64::MAX),
                match reason {
                    AndroidLogSourceDropReason::BufferOverflow => LogFollowDropReason::BufferOverflow,
                    AndroidLogSourceDropReason::OversizedLine => LogFollowDropReason::OversizedSourceLine,
                },
            )?,
        };
        self.emit(mapped);
        Ok(())
    }

    pub(crate) fn emit(&mut self, event: LogFollowProviderEvent) {
        if self.terminated {
            return;
        }
        self.flush_pending_overflow();
        if self.terminated {
            return;
        }
        let weight = match &event {
            LogFollowProviderEvent::Dropped(drop) => drop.count,
            _ => 1,
        };
        match self.sender.send(Ok(event)) {
            Yielded::Enqueued => {}
            Yielded::Dropped(_) => self.pending_overflow = self.pending_overflow.saturating_add(weight),
            Yielded::Terminated(_) => self.terminated = true,
        }
    }

    pub(crate) fn finish(&mut self, error: Option<TrailError>) {
        if self.terminated {
            return;
        }
        self.flush_pending_overflow();
        if self.terminated {
            return;
        }
        // What the bound gave up can no longer be counted in a marker: the follow says so instead
        // of ending as if nothing were missing.
        let error = error.or_else(|| {
            (self.pending_overflow > 0).then(|| {
                TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The Android log follow buffer overflow could not be delivered.",
                )
                .retryable(true)
            })
        });
        self.terminated = true;
        match error {
            Some(error) => self.sender.fail(error),
            None => self.sender.finish(),
        }
    }

    fn flush_pending_overflow(&mut self) {
        if self.pending_overflow == 0 || self.terminated {
            return;
        }
        match LogFollowDrop::new(self.pending_overflow, LogFollowDropReason::BufferOverflow) {
            Ok(drop) => match self.sender.send(Ok(LogFollowProviderEvent::Dropped(drop))) {
                Yielded::Enqueued => self.pending_overflow = 0,
                Yielded::Dropped(_) => {}
                Yielded::Terminated(_) => self.terminated = true,
            },
            Err(error) => {
                LOG.debug(
                    "Android log follow could not construct an overflow marker.",
                    &[("cause", LogValue::error(&error))],
                );
                self.terminated = true;
                self.sender.fail(error);
            }
        }
    }
}
