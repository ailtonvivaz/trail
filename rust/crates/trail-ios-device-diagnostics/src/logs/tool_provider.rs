//! The device's logs as the logs tool. Live: `os_trace_relay`, one pid or the whole device, for
//! an application or a device scope. Backfill: the ring of what Trail has already seen in this Session
//! generation; it never asks the device for its archive, and it says where its coverage starts.
//! Entries of apps without a development profile carry `<private>` in place of dynamic values; that
//! is the device's privacy and Trail cannot lift it, so a backfill says how many were affected.

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use trail_base::task::{OnDrop, run_to_completion};
use trail_base::{Buffering, DeviceId, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_diagnostics::{
    LogBackfillProviderPayload, LogBackfillRequest, LogBackfillScope, LogFollowLimits, LogFollowProviderSubscription,
    LogFollowRequest, LogsToolProvider, Subscription, dates,
};
use trail_ios_device_contracts::{IosDeviceChannel, IosDeviceInstalledApp, IosDeviceLogLines, IosDeviceLogsConnection};
use trail_logging::LogValue;
use trail_tools::ToolSessionContext;

use crate::{
    IosDeviceApplicationProcessResolver, IosDeviceCallError, IosDeviceDiagnosticsProvider, IosDeviceLogFollowPump,
    IosDeviceLogRecordMapper, IosDeviceLogRing, IosDeviceLogRingFeed, IosDeviceLogRingRead, IosDeviceToolCall,
    IosDeviceToolsLog,
};

/// Resolved target of a backfill read of the ring.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosDeviceBackfillTarget {
    pub process_id: Option<u32>,
    pub bundle_path: Option<String>,
}

#[async_trait]
impl LogsToolProvider<ToolSessionContext> for IosDeviceDiagnosticsProvider {
    fn provider_id(&self) -> &str {
        Self::PROVIDER_ID
    }

    async fn read_log_backfill(
        &self,
        request: &LogBackfillRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<LogBackfillProviderPayload> {
        self.require_ios_device(context)?;
        // Borrowed even for a device scope: it is where the generation's ring lives. No device call
        // is made for a device scope; an application scope resolves the installed app and any
        // running main pid, so closed or crashed apps still return lines already captured.
        let (ring, target) = IosDeviceToolCall::logs(
            context,
            "log backfill",
            |connection: Arc<dyn IosDeviceLogsConnection>| async move {
                let target = Self::backfill_target(request, connection.as_ref(), context.device_id()).await?;
                Ok::<_, IosDeviceCallError>((
                    IosDeviceLogRing::of(connection.as_ref(), &self.policy, &self.now),
                    target,
                ))
            },
        )
        .await?;

        let requested_at = (self.now)();
        let lookback = Duration::from_secs(u64::try_from(request.lookback_seconds).unwrap_or(0));
        let since = requested_at.checked_sub(lookback).unwrap_or(SystemTime::UNIX_EPOCH);
        let read = ring.read(
            since,
            target.process_id,
            target.bundle_path.as_deref(),
            usize::try_from(request.limit).unwrap_or(0),
        );
        Ok(Self::adding_redaction_diagnostic(Self::backfill_payload(read, request, since)))
    }

    async fn follow_logs(
        &self,
        request: &LogFollowRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<LogFollowProviderSubscription> {
        self.require_ios_device(context)?;
        IosDeviceToolCall::logs(context, "log follow", |connection: Arc<dyn IosDeviceLogsConnection>| async move {
            let ring = IosDeviceLogRing::of(connection.as_ref(), &self.policy, &self.now);
            Self::open_follow(request, connection.as_ref(), context.device_id(), Some(ring)).await
        })
        .await
    }
}

/// The steps take the connection, not the Session.
impl IosDeviceDiagnosticsProvider {
    /// The ring's read as the provider payload: what the limits left out is counted as dropped, and
    /// a lookback that reaches before the ring's coverage says so
    /// (`ios_device_log_backfill_partial`).
    pub fn backfill_payload(
        read: IosDeviceLogRingRead,
        request: &LogBackfillRequest,
        since: SystemTime,
    ) -> LogBackfillProviderPayload {
        let dropped = read.limited_count + read.rejected_count + read.byte_limited_count;
        let mut diagnostics = Vec::new();
        if read.coverage_start > since {
            let seen = read.read_at.duration_since(read.coverage_start).map_or(0, |span| span.as_secs());
            let covered = request.lookback_seconds.min(i64::try_from(seen).unwrap_or(i64::MAX));
            diagnostics.push(SafeDiagnostic::new(
                "ios_device_log_backfill_partial",
                "Trail has seen this log only from coverageStart on; older lines are in the device archive, \
                 which `trail logs export` writes.",
                vec![
                    DiagnosticField::new("coverageStart", dates::format(read.coverage_start)),
                    DiagnosticField::new("requestedSeconds", request.lookback_seconds.to_string()),
                    DiagnosticField::new("coveredSeconds", covered.to_string()),
                ],
            ));
        }
        LogBackfillProviderPayload {
            entries: read.entries,
            truncated: dropped > 0,
            dropped_line_count: i64::try_from(dropped).unwrap_or(i64::MAX),
            diagnostics,
            coverage_start: Some(read.coverage_start),
        }
    }

    /// The pid and bundle path of an application-scoped backfill (the pid is `None` when the
    /// installed app is not running, so the ring still returns captured lines of its main
    /// executable); both are `None` for the whole device. Fails `application_not_installed` when the
    /// requested app is missing.
    pub async fn backfill_target(
        request: &LogBackfillRequest,
        connection: &dyn IosDeviceLogsConnection,
        device_id: &DeviceId,
    ) -> Result<IosDeviceBackfillTarget, IosDeviceCallError> {
        if request.scope != LogBackfillScope::Application {
            return Ok(IosDeviceBackfillTarget { process_id: None, bundle_path: None });
        }
        let Some(application_id) = request.application_id.as_deref() else {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Application-scoped log backfill requires an application identifier.",
            )
            .detail("field", "applicationId")
            .into());
        };
        match Self::resolve_application(application_id, connection).await? {
            (Some(app), process_id) => Ok(IosDeviceBackfillTarget { process_id, bundle_path: Some(app.path) }),
            (None, _) => Err(application_not_installed(application_id, device_id).into()),
        }
    }

    /// Has the device write its log archive (the tar of a `.logarchive`) to `destination`: only for
    /// the explicit export, never part of a backfill. Returns the bytes written.
    pub async fn export_archive(
        connection: &dyn IosDeviceLogsConnection,
        since: SystemTime,
        destination: &Path,
        size_limit_bytes: u64,
    ) -> Result<i64, IosDeviceCallError> {
        let logs = connection.log_services()?;
        Ok(logs.write_log_archive(since, size_limit_bytes, destination).await?)
    }

    pub async fn open_follow(
        request: &LogFollowRequest,
        connection: &dyn IosDeviceLogsConnection,
        device_id: &DeviceId,
        ring: Option<Arc<IosDeviceLogRing>>,
    ) -> Result<LogFollowProviderSubscription, IosDeviceCallError> {
        let mut process_id = None;
        if request.scope == LogBackfillScope::Application
            && let Some(application_id) = request.application_id.as_deref()
        {
            process_id = Some(Self::resolve_process_id(application_id, connection, device_id).await?);
        }
        let logs = connection.log_services()?;

        let (sender, events) = event_stream(Buffering::Oldest(LogFollowLimits::MAXIMUM_BUFFERED_EVENTS));
        let pump = Arc::new(IosDeviceLogFollowPump::new(sender.clone(), device_id.clone(), ring.clone()));
        // The feed starts before the channel so the ring's coverage never begins after its first
        // line.
        let feed = ring.as_ref().map(|ring| ring.begin(process_id));
        let unopened = {
            let ring = ring.clone();
            OnDrop::new(move || end_feed(ring.as_deref(), feed))
        };
        let handler = pump.clone();
        let received = Arc::new(move |event| handler.handle(event));
        let channel = logs.open_log_stream(process_id, IosDeviceLogLines::AllButDebug, received).await?;
        unopened.disarm();
        let follow = Arc::new(Follow { channel, pump, ring, feed, closed: AtomicBool::new(false) });
        // A consumer that stops reading ends the stream on the device too.
        let runtime = tokio::runtime::Handle::current();
        let ended = follow.clone();
        sender.on_termination(move |_| {
            runtime.spawn(async move { ended.close().await });
        });
        Ok(Subscription::new(events, move || {
            let follow = follow.clone();
            // Closing goes to its end even when the caller stops waiting.
            run_to_completion(async move { follow.close().await })
        }))
    }

    /// The pid of the application's main process, from the device's app and process lists.
    pub async fn resolve_process_id(
        application_id: &str,
        connection: &dyn IosDeviceLogsConnection,
        device_id: &DeviceId,
    ) -> Result<u32, IosDeviceCallError> {
        let (app, pid) = Self::resolve_application(application_id, connection).await?;
        if app.is_none() {
            return Err(application_not_installed(application_id, device_id).into());
        }
        pid.ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::ApplicationNotRunning,
                "The requested application is not running on the physical iOS device.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str())
            .detail("scope", LogBackfillScope::Application.as_str())
            .detail("applicationId", application_id)
            .into()
        })
    }

    async fn resolve_application(
        application_id: &str,
        connection: &dyn IosDeviceLogsConnection,
    ) -> Result<(Option<IosDeviceInstalledApp>, Option<u32>), IosDeviceCallError> {
        let services = connection.device_services()?;
        let apps = services.installed_apps(true).await?;
        let processes = services.running_processes().await?;
        let (app, pid) = IosDeviceApplicationProcessResolver::resolve_application(application_id, &apps, &processes);
        Ok((app.cloned(), pid))
    }

    /// Adds the note that the device redacted values, when some entries show it.
    pub fn adding_redaction_diagnostic(mut payload: LogBackfillProviderPayload) -> LogBackfillProviderPayload {
        let redacted = payload.entries.iter().filter(|entry| IosDeviceLogRecordMapper::is_redacted(entry)).count();
        if redacted > 0 {
            payload.diagnostics.push(SafeDiagnostic::new(
                "ios_device_log_values_redacted",
                "The device hides dynamic values of apps that are not signed for development as <private>.",
                vec![DiagnosticField::new("count", redacted.to_string())],
            ));
        }
        payload
    }
}

fn application_not_installed(application_id: &str, device_id: &DeviceId) -> TrailError {
    TrailError::new(
        TrailErrorCode::ApplicationNotInstalled,
        "The requested application is not installed on the physical iOS device.",
    )
    .detail("deviceId", device_id.as_str())
    .detail("applicationId", application_id)
}

fn end_feed(ring: Option<&IosDeviceLogRing>, feed: Option<IosDeviceLogRingFeed>) {
    if let (Some(ring), Some(feed)) = (ring, feed) {
        ring.end(feed);
    }
}

/// Closes a log follow once: the channel on the device first (no event after it returns), then the
/// stream.
struct Follow {
    channel: Arc<dyn IosDeviceChannel>,
    pump: Arc<IosDeviceLogFollowPump>,
    ring: Option<Arc<IosDeviceLogRing>>,
    feed: Option<IosDeviceLogRingFeed>,
    closed: AtomicBool,
}

impl Follow {
    async fn close(&self) {
        if self.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        if let Err(error) = self.channel.close().await {
            IosDeviceToolsLog::LOGS
                .debug("the device log channel did not close cleanly", &[("error", LogValue::error(&error))]);
        }
        self.pump.finish();
        // After the channel closed no line arrives: the ring stops counting this scope as seen.
        end_feed(self.ring.as_deref(), self.feed);
    }
}
