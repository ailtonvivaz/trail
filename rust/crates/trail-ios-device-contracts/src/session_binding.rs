//! What the Session shows a generation, turned into the application policy.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, SystemTime};

use futures_util::FutureExt;
use trail_base::EventStream;
use trail_runtime::{ConfirmationRequest, SessionConnectionContext};

use crate::{IosDeviceApplicationPolicy, no_changes};

/// The exits Trail asked for on this generation (`terminate`, relaunch, uninstall, reset): the
/// application policy's `will_terminate` writes here just before it ends a process, and the crash
/// watcher reads it so that exit is not reported as a crash. The daemon's own expected-exit book
/// covers the operations it wraps; this covers the signals the connection sends inside one.
pub struct IosDeviceExpectedExits {
    requests: Mutex<HashMap<String, SystemTime>>,
    now: Arc<dyn Fn() -> SystemTime + Send + Sync>,
}

impl Default for IosDeviceExpectedExits {
    fn default() -> Self {
        Self::new(Arc::new(SystemTime::now))
    }
}

impl IosDeviceExpectedExits {
    /// How long after the request an exit of the app still counts as asked for.
    pub const WINDOW: Duration = Duration::from_secs(30);

    pub fn new(now: Arc<dyn Fn() -> SystemTime + Send + Sync>) -> Self {
        Self { requests: Mutex::default(), now }
    }

    pub fn will_terminate(&self, application_id: &str) {
        let now = (self.now)();
        self.requests.lock().unwrap_or_else(PoisonError::into_inner).insert(application_id.to_owned(), now);
    }

    /// Whether an exit of `application_id` at `date` was asked for. An exit seen a moment before the
    /// request was recorded (clock skew) still counts.
    ///
    /// Only a process that already ran when Trail asked is covered: the relaunched app that then
    /// dies is a crash. `process_started_at` is `None` for a process that ran before the watch.
    pub fn covers(&self, application_id: &str, process_started_at: Option<SystemTime>, date: SystemTime) -> bool {
        let asked = self.requests.lock().unwrap_or_else(PoisonError::into_inner).get(application_id).copied();
        asked.is_some_and(|asked| {
            if process_started_at.is_some_and(|started| started > asked) {
                return false;
            }
            // `duration_since` fails when `date` is the earlier one, and then says by how much.
            match date.duration_since(asked) {
                Ok(after) => after <= Self::WINDOW,
                Err(before) => before.duration() <= Duration::from_secs(1),
            }
        })
    }
}

/// Holds what the Session shows this generation (`SessionConnectionContext`) and turns it into the
/// application policy. Fail closed until bound: no app under test, nothing confirmable, so a missing
/// binding can never act on a device.
#[derive(Clone, Default)]
pub struct IosDeviceSessionBinding {
    context: Arc<Mutex<Option<SessionConnectionContext>>>,
}

impl IosDeviceSessionBinding {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn bind(&self, context: SessionConnectionContext) {
        *self.context.lock().unwrap_or_else(PoisonError::into_inner) = Some(context);
    }

    fn context(&self) -> Option<SessionConnectionContext> {
        self.context.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// Signals each time the Session's selected application changes; ends at once before the Runtime
    /// binds.
    pub fn selection_changes(&self) -> EventStream<()> {
        match self.context() {
            Some(context) => (context.selection_changes)(),
            None => no_changes(),
        }
    }

    /// The Session's selected application; `None` before the Runtime binds the context or with none
    /// selected.
    pub async fn selected_application_id(&self) -> Option<String> {
        let context = self.context()?;
        (context.selected_application_id)().await
    }

    pub fn policy(&self, expected_exits: Arc<IosDeviceExpectedExits>) -> IosDeviceApplicationPolicy {
        let under_test = self.clone();
        let confirming = self.clone();
        IosDeviceApplicationPolicy {
            is_under_test: Arc::new(move |bundle_identifier: String| {
                let binding = under_test.clone();
                async move {
                    match binding.context() {
                        Some(context) => {
                            (context.selected_application_id)().await.as_deref() == Some(&*bundle_identifier)
                        }
                        None => false,
                    }
                }
                .boxed()
            }),
            confirm: Arc::new(move |request: ConfirmationRequest| {
                let binding = confirming.clone();
                async move {
                    match binding.context() {
                        Some(context) => (context.require_confirmation)(request).await,
                        None => Err(request.required_error()),
                    }
                }
                .boxed()
            }),
            will_terminate: Arc::new(move |bundle_identifier: String| {
                expected_exits.will_terminate(&bundle_identifier);
                async {}.boxed()
            }),
        }
    }
}
