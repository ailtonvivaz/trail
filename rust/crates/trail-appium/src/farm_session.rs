//! One open session on a server: its requests, how long it sat unused and why it ended.

use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use reqwest::Method;
use serde_json::Value;
use tokio::sync::watch;
use trail_base::{DeviceId, DevicePlatform, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult};

use crate::adapter::AppiumHost;
use crate::client::WebDriverClient;
use crate::commands::CommandTable;
use crate::failure::{Effect, WebDriverFailure, trail_error};
use crate::locked;

const READ_TIMEOUT: Duration = Duration::from_secs(60);
const CHANGE_TIMEOUT: Duration = Duration::from_secs(90);

/// Why a session is over, in words for the person and the agent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SessionEnd {
    Stopped,
    EndedByServer,
    Idle,
}

impl SessionEnd {
    pub(crate) fn message(self) -> &'static str {
        match self {
            Self::Stopped => "The device was stopped. Start it again to use it.",
            Self::EndedByServer => {
                "The server ended the session, for instance by its own idle or time limit. Start the device again."
            }
            Self::Idle => "Trail ended the session after no command for the idle limit. Start the device again.",
        }
    }

    pub(crate) fn error(self) -> TrailError {
        TrailError::new(TrailErrorCode::DeviceNotReady, self.message()).retryable(true)
    }
}

struct Activity {
    running: usize,
    opened_at: u64,
    last_command_ended_at: u64,
    ended: Option<SessionEnd>,
}

pub(crate) struct FarmSession {
    pub(crate) device_id: DeviceId,
    pub(crate) session_id: String,
    pub(crate) attempt: String,
    pub(crate) idle_limit: Duration,
    pub(crate) client: Arc<WebDriverClient>,
    pub(crate) commands: CommandTable,
    clock: SharedClock,
    host: Weak<AppiumHost>,
    activity: Mutex<Activity>,
    /// Set when the session is over, so a command still waiting for its answer stops waiting.
    over: watch::Sender<bool>,
    idle_watch: Mutex<Option<OwnedTask<()>>>,
}

/// Held while a command of the person or agent runs. The idle limit counts from its end.
pub(crate) struct Command<'a>(&'a FarmSession);

impl Drop for Command<'_> {
    fn drop(&mut self) {
        let mut activity = locked(&self.0.activity);
        activity.running -= 1;
        activity.last_command_ended_at = self.0.clock.now();
    }
}

impl FarmSession {
    pub(crate) fn new(
        host: &Arc<AppiumHost>,
        device_id: DeviceId,
        session_id: String,
        attempt: String,
        idle_limit: Duration,
        client: Arc<WebDriverClient>,
    ) -> Arc<Self> {
        let clock = host.clock.clone();
        let now = clock.now();
        let session = Arc::new(Self {
            device_id,
            session_id,
            attempt,
            idle_limit,
            client,
            commands: CommandTable::default(),
            clock,
            host: Arc::downgrade(host),
            activity: Mutex::new(Activity { running: 0, opened_at: now, last_command_ended_at: now, ended: None }),
            idle_watch: Mutex::new(None),
            over: watch::Sender::new(false),
        });
        *locked(&session.idle_watch) = Some(OwnedTask::spawn(watch_idle(Arc::downgrade(&session))));
        session
    }

    pub(crate) fn platform(&self) -> DevicePlatform {
        self.device_id.namespace().platform()
    }

    pub(crate) fn now(&self) -> u64 {
        self.clock.now()
    }

    pub(crate) async fn sleep(&self, duration: Duration) {
        self.clock.sleep_for(duration).await;
    }

    pub(crate) fn command(&self) -> TrailResult<Command<'_>> {
        let mut activity = locked(&self.activity);
        if let Some(end) = activity.ended {
            return Err(end.error());
        }
        activity.running += 1;
        Ok(Command(self))
    }

    /// Whether a command ran recently enough to ask the server something the person did not.
    pub(crate) fn used_within(&self, window: Duration) -> bool {
        let activity = locked(&self.activity);
        activity.ended.is_none() && (activity.running > 0 || self.since(activity.last_command_ended_at) <= window)
    }

    pub(crate) fn open_for(&self) -> Duration {
        self.since(locked(&self.activity).opened_at)
    }

    /// `None` while a command runs.
    pub(crate) fn closes_in(&self) -> Option<Duration> {
        let activity = locked(&self.activity);
        (activity.running == 0).then(|| self.idle_limit.saturating_sub(self.since(activity.last_command_ended_at)))
    }

    pub(crate) fn mark_ended(&self, end: SessionEnd) {
        locked(&self.activity).ended.get_or_insert(end);
        self.over.send_replace(true);
    }

    pub(crate) fn end(&self) -> Option<SessionEnd> {
        locked(&self.activity).ended
    }

    fn since(&self, instant: u64) -> Duration {
        Duration::from_nanos(self.clock.now().saturating_sub(instant))
    }

    /// One request inside the session. A read whose answer was lost is asked once more.
    pub(crate) async fn send(
        &self,
        method: &Method,
        path: &str,
        body: Option<&Value>,
        effect: Effect,
    ) -> Result<Value, WebDriverFailure> {
        let path = format!("session/{}/{path}", self.session_id);
        let timeout = match effect {
            Effect::Read => READ_TIMEOUT,
            Effect::Change => CHANGE_TIMEOUT,
        };
        let mut over = self.over.subscribe();
        let exchange = async {
            let answer = self.client.request(method.clone(), &path, body, timeout).await;
            if effect == Effect::Read && matches!(answer, Err(WebDriverFailure::NoAnswer { .. })) {
                return self.client.request(method.clone(), &path, body, timeout).await;
            }
            answer
        };
        let answer = tokio::select! {
            biased;
            answer = exchange => answer,
            // The sender lives as long as this session, so this only fires once it is over.
            _ = over.wait_for(|over| *over) => return Err(WebDriverFailure::session_gone()),
        };
        if answer.as_ref().is_err_and(WebDriverFailure::is_session_gone)
            && let Some(host) = self.host.upgrade()
        {
            host.ended_by_server(self);
        }
        answer
    }

    pub(crate) fn error(&self, failure: &WebDriverFailure, operation: &str, effect: Effect) -> TrailError {
        match self.end() {
            Some(end) if failure.is_session_gone() => end.error(),
            _ => trail_error(failure, operation, effect),
        }
    }

    pub(crate) async fn read(&self, path: &str, operation: &str) -> TrailResult<Value> {
        self.send(&Method::GET, path, None, Effect::Read)
            .await
            .map_err(|failure| self.error(&failure, operation, Effect::Read))
    }
}

/// Ends the session once no command ran for the idle limit. Sends nothing to the server before.
async fn watch_idle(session: Weak<FarmSession>) {
    loop {
        let (clock, deadline) = {
            let Some(session) = session.upgrade() else { return };
            let clock = session.clock.clone();
            let limit = u64::try_from(session.idle_limit.as_nanos()).unwrap_or(u64::MAX);
            let mut activity = locked(&session.activity);
            if activity.ended.is_some() {
                return;
            }
            let from = if activity.running > 0 { clock.now() } else { activity.last_command_ended_at };
            let deadline = from.saturating_add(limit);
            if clock.now() >= deadline {
                // Under the same lock as the check: no command starts on a session about to end.
                activity.ended = Some(SessionEnd::Idle);
                drop(activity);
                if let Some(host) = session.host.upgrade() {
                    host.ended_idle(&session);
                }
                return;
            }
            drop(activity);
            (clock, deadline)
        };
        clock.sleep_until(deadline).await;
    }
}
