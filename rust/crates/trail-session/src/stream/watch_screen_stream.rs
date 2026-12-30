//! The screen of a Session this daemon already has, for a viewer that changes nothing on it.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use tokio::sync::Notify;
use tokio::task::JoinHandle;
use trail_base::{DeviceId, OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_stream::{PlatformScreenStreamSubscription, ScreenStream, ScreenStreamOutputConnection};

use crate::{PassiveSessionAccess, RuntimeCoordinator, SessionGenerationEvent};

static LOG: Logger = Logger::new(Area::Runtime, "session");

impl RuntimeCoordinator {
    /// The screen of a Session this daemon already has, for a viewer that changes nothing on it:
    /// another Trail on this host showing a device this one holds.
    ///
    /// It waits for a live generation of `device_id` and opens none. It rides that generation as a
    /// passive companion (`session_generations`): no lease, so no presence, no agent control and
    /// no claim; idle retirement ignores it; it carries no touches; a failure through it never
    /// retires the generation. It ends when the generation starts retiring. Dropping the future
    /// while it waits ends the wait.
    pub async fn watch_screen_stream(&self, device_id: &DeviceId) -> TrailResult<ScreenStream> {
        let mut generations = self.session_generations(device_id);
        while let Some(event) = generations.next().await {
            let SessionGenerationEvent::Ready(access) = event else { continue };
            match WatchedScreenStream::open(&access).await {
                Ok(stream) => return Ok(stream),
                Err(error) if error.code == TrailErrorCode::SessionStale => {
                    // The generation began retiring between its publication and the subscription:
                    // the next one is watched instead.
                    LOG.debug(
                        "Watched generation retired before its screen stream opened",
                        &[
                            ("device", LogValue::public(device_id.clone())),
                            ("generation", LogValue::public(access.generation())),
                        ],
                    );
                }
                Err(error) => return Err(error),
            }
        }
        Err(TrailError::new(TrailErrorCode::DaemonUnavailable, "Trail closed while waiting for a Session to watch.")
            .retryable(true))
    }
}

/// One watched stream: the subscription opened inside a passive call on the generation's platform
/// connection, held open until the viewer closes it or the generation retires (which ends the
/// passive call).
struct WatchedScreenStream;

impl WatchedScreenStream {
    async fn open(access: &PassiveSessionAccess) -> TrailResult<ScreenStream> {
        let ride = Arc::new(WatchedScreenStreamRide::default());
        let task = {
            let (ride, access) = (ride.clone(), access.clone());
            tokio::spawn(async move {
                let call_ride = ride.clone();
                let call = access.with_platform_connection::<dyn ScreenStreamOutputConnection, _, _, _>(
                    move |output| async move {
                        let subscription = output.open_screen_stream().await?;
                        if call_ride.hold(subscription) {
                            call_ride.wait_for_end().await;
                        }
                        Ok(())
                    },
                );
                // A call the retiring generation ended comes back here as `session_stale`.
                if let Err(error) = call.await {
                    ride.fail(error);
                }
                ride.finish();
            })
        };
        let subscription = {
            // A viewer that goes away while it waits ends the ride, and with it the passive call.
            let waiting = OnDrop::new({
                let ride = ride.clone();
                move || ride.finish()
            });
            let subscription = ride.subscription().await;
            waiting.disarm();
            subscription
        };
        let subscription = match subscription {
            Ok(subscription) => subscription,
            Err(error) => {
                ride.finish();
                joined(task).await;
                return Err(error);
            }
        };
        let task = Arc::new(Mutex::new(Some(task)));
        let next = {
            let subscription = subscription.clone();
            move || {
                let subscription = subscription.clone();
                async move { subscription.next().await }
            }
        };
        let request_keyframe = {
            let subscription = subscription.clone();
            move || subscription.request_keyframe()
        };
        let set_rate = {
            let subscription = subscription.clone();
            move |rate| subscription.set_rate(rate)
        };
        let close = move || {
            let ride = ride.clone();
            let task = lock(&task).take();
            async move {
                ride.finish();
                if let Some(task) = task {
                    joined(task).await;
                }
            }
        };
        Ok(ScreenStream::new(
            format!("stream-watch-{}", uuid::Uuid::new_v4()),
            access.device_id().clone(),
            access.session_id(),
            access.generation(),
            next,
            request_keyframe,
            close,
        )
        .with_codec(subscription.codec())
        .with_rate(set_rate))
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every change behind these locks completes before the lock is let go.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Waits for the passive call's task to end; a panic in it is a bug and goes on up.
async fn joined(task: JoinHandle<()>) {
    if let Err(error) = task.await {
        if error.is_panic() {
            std::panic::resume_unwind(error.into_panic());
        }
        // Only the runtime shutting down cancels it, and nothing is left to wait for.
        LOG.debug("watched_stream_call_cancelled", &[("cause", LogValue::error(&error))]);
    }
}

#[derive(Default)]
struct RideState {
    held: Option<Arc<dyn PlatformScreenStreamSubscription>>,
    failure: Option<TrailError>,
    finished: bool,
}

/// Hands the subscription from the passive call to the viewer and ends both together.
#[derive(Default)]
struct WatchedScreenStreamRide {
    state: Mutex<RideState>,
    changed: Notify,
}

impl WatchedScreenStreamRide {
    /// False when the ride already ended: the subscription is cancelled here.
    fn hold(&self, subscription: Arc<dyn PlatformScreenStreamSubscription>) -> bool {
        {
            let mut state = lock(&self.state);
            if !state.finished {
                state.held = Some(subscription);
                drop(state);
                self.changed.notify_waiters();
                return true;
            }
        }
        subscription.cancel();
        false
    }

    async fn subscription(&self) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        loop {
            let changed = self.changed.notified();
            {
                let state = lock(&self.state);
                if let Some(held) = &state.held {
                    return Ok(held.clone());
                }
                if state.finished {
                    return Err(ended_error(&state));
                }
            }
            changed.await;
        }
    }

    fn fail(&self, error: TrailError) {
        let mut state = lock(&self.state);
        if state.failure.is_none() {
            state.failure = Some(error);
        }
    }

    async fn wait_for_end(&self) {
        loop {
            let changed = self.changed.notified();
            if lock(&self.state).finished {
                return;
            }
            changed.await;
        }
    }

    fn finish(&self) {
        let held = {
            let mut state = lock(&self.state);
            if state.finished {
                return;
            }
            state.finished = true;
            state.held.clone()
        };
        if let Some(held) = held {
            held.cancel();
        }
        self.changed.notify_waiters();
    }
}

fn ended_error(state: &RideState) -> TrailError {
    state.failure.clone().unwrap_or_else(|| {
        TrailError::new(TrailErrorCode::SessionStale, "The watched Session ended before its screen stream opened.")
            .retryable(true)
    })
}
