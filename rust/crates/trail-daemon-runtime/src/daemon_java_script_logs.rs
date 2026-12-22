//! The JavaScript side of the Logs Tool for a React Native app with its Metro reachable.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime};

use trail_base::{Buffering, EventStream, OwnedTask, TrailResult, event_stream};
use trail_diagnostics::{
    CloseSubscription, LogBackfillRequest, LogBackfillResult, LogBackfillScope, LogEntry, LogFollowLimits,
    LogFollowProviderEvent, LogFollowProviderSubscription, LogSource, LogSourceMerge,
};
use trail_logging::{Area, LogValue, Logger};
use trail_react_native::{
    MetroEndpoint, MetroHttpPosting, MetroSymbolicator, ReactNativeConsoleReader, ReactNativeInspectorError,
};

use crate::{ConnectReactNative, LocateReactNative, connected_react_native};

pub(crate) static LOG: Logger = Logger::new(Area::Daemon, "javascript-logs");

/// Each read opens its own inspector session, so it coexists with the network source and with React
/// Native DevTools when the target allows several.
#[derive(Clone)]
pub struct DaemonJavaScriptLogs {
    connect: ConnectReactNative,
    symbolicator_http: Option<Arc<dyn MetroHttpPosting>>,
    reattach_delay: Duration,
}

type FollowedEvents = EventStream<TrailResult<LogFollowProviderEvent>>;

/// One attached console: what it says, how to end it and who turns its frames into source files.
struct Attached {
    events: FollowedEvents,
    close: CloseSubscription,
    symbolicator: MetroSymbolicator,
    target_id: String,
}

impl DaemonJavaScriptLogs {
    pub fn new(connect: ConnectReactNative) -> Self {
        Self { connect, symbolicator_http: None, reattach_delay: Duration::from_secs(1) }
    }

    pub fn with_symbolicator_http(mut self, http: Arc<dyn MetroHttpPosting>) -> Self {
        self.symbolicator_http = Some(http);
        self
    }

    pub fn with_reattach_delay(mut self, delay: Duration) -> Self {
        self.reattach_delay = delay;
        self
    }

    /// Adds the app's buffered console to a system backfill (or answers alone for `source: js`).
    pub async fn backfill(
        &self,
        request: &LogBackfillRequest,
        system: LogBackfillResult,
        locate: &LocateReactNative,
        now: SystemTime,
    ) -> Result<LogBackfillResult, ReactNativeInspectorError> {
        let application_id = match &request.application_id {
            Some(application_id)
                if request.source != Some(LogSource::System) && request.scope == LogBackfillScope::Application =>
            {
                application_id
            }
            _ => return Ok(system),
        };
        let limit = usize::try_from(request.limit).unwrap_or(usize::MAX);
        let javascript = match self.console(application_id, request, limit, locate, now).await {
            Ok(javascript) => javascript,
            // Asked for JavaScript only: say why there is none. Otherwise the system logs stand.
            Err(error) if request.source == Some(LogSource::Javascript) => return Err(error),
            Err(error) => {
                LOG.debug(
                    "JavaScript logs unavailable for backfill",
                    &[("error.type", LogValue::error_type(&error)), ("error", LogValue::private(&error))],
                );
                return Ok(system);
            }
        };
        let mut entries = LogSourceMerge::merge(system.entries, javascript);
        let overflow = entries.len().saturating_sub(limit);
        entries.drain(..overflow);
        Ok(LogBackfillResult {
            request: request.clone(),
            entries,
            truncated: system.truncated || overflow > 0,
            ..system
        })
    }

    /// The buffered console entries of the last `lookback_seconds`.
    async fn console(
        &self,
        application_id: &str,
        request: &LogBackfillRequest,
        limit: usize,
        locate: &LocateReactNative,
        now: SystemTime,
    ) -> Result<Vec<LogEntry>, ReactNativeInspectorError> {
        let (target, endpoint) = connected_react_native(application_id, locate).await?;
        let lookback = Duration::from_secs(u64::try_from(request.lookback_seconds).unwrap_or(0));
        let oldest = now.checked_sub(lookback).unwrap_or(SystemTime::UNIX_EPOCH);
        let connection = (self.connect)(target, endpoint.clone()).await?;
        let mut read = ReactNativeConsoleReader::backfill(connection, limit).await?;
        read.retain(|entry| {
            LogSourceMerge::date(entry.source_timestamp.as_deref()).is_none_or(|written| written >= oldest)
        });
        Ok(self.symbolicator(endpoint).symbolicate(read).await)
    }

    /// A follow of the app's console that outlives a relaunch: when the session ends it looks the
    /// app up again and reattaches, taking the new process's replay (all of it is new).
    pub async fn follow(
        &self,
        application_id: &str,
        locate: LocateReactNative,
    ) -> Result<LogFollowProviderSubscription, ReactNativeInspectorError> {
        // The first attach happens now so a caller asking for JavaScript only hears why not.
        let first = self.attach(application_id, &locate, false).await?;
        let (sender, stream) = event_stream(Buffering::Newest(LogFollowLimits::MAXIMUM_BUFFERED_EVENTS));
        // The session the follow reads now, so closing the follow closes whichever is live.
        let current = Arc::new(Mutex::new(Some(first.close.clone())));
        let live = current.clone();
        let (logs, application_id, output) = (self.clone(), application_id.to_owned(), sender.clone());
        let pump = OwnedTask::spawn(async move {
            let mut active = Some(first);
            loop {
                if let Some(Attached { mut events, close, symbolicator, .. }) = active.take() {
                    while let Some(event) = events.next().await {
                        match event {
                            Ok(LogFollowProviderEvent::Entry(entry)) => {
                                let resolved = symbolicator.symbolicate(vec![entry.clone()]).await;
                                let entry = resolved.into_iter().next().unwrap_or(entry);
                                output.send(Ok(LogFollowProviderEvent::Entry(entry)));
                            }
                            Ok(event) => {
                                output.send(Ok(event));
                            }
                            Err(error) => {
                                LOG.debug(
                                    "JavaScript log session ended",
                                    &[
                                        ("error.type", LogValue::error_type(&error)),
                                        ("error", LogValue::private(&error)),
                                    ],
                                );
                                break;
                            }
                        }
                    }
                    close().await;
                }
                tokio::time::sleep(logs.reattach_delay).await;
                match logs.attach(&application_id, &locate, true).await {
                    Ok(next) => {
                        *locked(&live) = Some(next.close.clone());
                        LOG.debug(
                            "JavaScript log session reattached",
                            &[("target", LogValue::id(&next.target_id))],
                        );
                        active = Some(next);
                    }
                    Err(error) => LOG.debug(
                        "JavaScript log reattach pending",
                        &[("error.type", LogValue::error_type(&error)), ("error", LogValue::private(&error))],
                    ),
                }
            }
        });
        let pump = Arc::new(Mutex::new(Some(pump)));
        Ok(LogFollowProviderSubscription::new(stream, move || {
            let (pump, current, sender) = (pump.clone(), current.clone(), sender.clone());
            async move {
                // The pump is over before the live session is read: it cannot attach another one.
                let running = locked(&pump).take();
                if let Some(pump) = running {
                    pump.cancel();
                    pump.value().await;
                }
                let live = locked(&current).take();
                if let Some(close) = live {
                    close().await;
                }
                sender.finish();
            }
        }))
    }

    async fn attach(
        &self,
        application_id: &str,
        locate: &LocateReactNative,
        include_replay: bool,
    ) -> Result<Attached, ReactNativeInspectorError> {
        let (target, endpoint) = connected_react_native(application_id, locate).await?;
        let target_id = target.id.clone();
        let connection = (self.connect)(target, endpoint.clone()).await?;
        let subscription = ReactNativeConsoleReader::follow(connection, include_replay).await?;
        let (events, close) = subscription.into_parts();
        Ok(Attached { events, close, symbolicator: self.symbolicator(endpoint), target_id })
    }

    fn symbolicator(&self, endpoint: MetroEndpoint) -> MetroSymbolicator {
        match &self.symbolicator_http {
            Some(http) => MetroSymbolicator::with_http(endpoint, http.clone()),
            None => MetroSymbolicator::new(endpoint),
        }
    }
}

fn locked<T>(value: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every change is one assignment, so a panic cannot leave the value half changed.
    value.lock().unwrap_or_else(PoisonError::into_inner)
}
