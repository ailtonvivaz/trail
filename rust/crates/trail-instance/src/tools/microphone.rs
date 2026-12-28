//! A fixed input belongs to the app process. Observing it never opens a host device.
use super::{Connection, Feature};
use std::sync::{Arc, Mutex, PoisonError};
use trail_base::{ChangeSignal, OwnedTask, SharedClock, TrailResult};
use trail_session::DeviceSessionAccess;
use trail_tools::MicrophoneState;

pub struct Activity {
    pub recording: bool,
    pub completed: u64,
    /// A recording cannot last longer than this in the provider's current profile.
    pub max_duration: std::time::Duration,
}

#[derive(Default)]
pub(crate) struct Updates {
    pub(crate) signal: ChangeSignal<()>,
    last: Mutex<LastReading>,
}

#[derive(Default)]
struct LastReading {
    activity: Option<(bool, u64)>,
    cutoff: Option<OwnedTask<()>>,
}

impl Updates {
    pub(super) fn reset(&self) {
        *self.last.lock().unwrap_or_else(PoisonError::into_inner) = LastReading::default();
    }

    /// The app can hit the recorder's limit without another action. Read once at its
    /// deadline. Only the engine knows whether it saved or discarded the recording.
    fn observed(&self, activity: &Activity, clock: &SharedClock) {
        if self.signal.observer_count() == 0 {
            self.reset();
            return;
        }
        let mut last = self.last.lock().unwrap_or_else(PoisonError::into_inner);
        let current = (activity.recording, activity.completed);
        if last.activity == Some(current) {
            return;
        }
        // A read from another client may be the first indication of an autonomous stop.
        let changed = last.activity.replace(current).is_some();
        last.cutoff = activity.recording.then(|| Self::schedule(activity, clock, self.signal.clone()));
        drop(last);
        if changed {
            self.signal.notify_all();
        }
    }

    fn schedule(activity: &Activity, clock: &SharedClock, signal: ChangeSignal<()>) -> OwnedTask<()> {
        let delay = u64::try_from(activity.max_duration.as_nanos()).unwrap_or(u64::MAX);
        let deadline = clock.now().saturating_add(delay);
        let clock = clock.clone();
        OwnedTask::spawn(async move {
            clock.sleep_until(deadline).await;
            signal.notify_all();
        })
    }
}

pub async fn state(access: DeviceSessionAccess) -> TrailResult<MicrophoneState> {
    let device_id = access.device_id().as_str().to_owned();
    access
        .with_platform_connection(|connection: Arc<Connection>| async move {
            connection.ready()?;
            let activity = connection.service(Feature::Microphone)?.microphone().await?;
            let completed = i64::try_from(activity.completed).map_err(|_| crate::invalid_reply("recordings"))?;
            connection.events.microphone.observed(&activity, &connection.clock);
            Ok(MicrophoneState {
                device_id,
                application_id: Some(connection.app.clone()),
                source: "testSignal".into(),
                supported_sources: Vec::new(),
                unsupported_reason: None,
                injecting: activity.recording,
                completed_recordings: Some(completed),
                pending: false,
                permission: "unavailable".into(),
                history: Vec::new(),
                level: None,
                selection: None,
                audio_duration: None,
                inputs: Vec::new(),
                default_input: None,
            })
        })
        .await
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use std::time::Duration;
    use trail_base::testing::FakeRuntimeClock;

    #[tokio::test]
    async fn a_direct_read_wakes_other_clients_only_when_the_recorder_changed() {
        let clock: SharedClock = Arc::new(FakeRuntimeClock::new(0));
        let changes = Updates::default();
        let mut subscription = changes.signal.changes(None);
        let mut state = Activity { recording: true, completed: 0, max_duration: Duration::from_secs(60) };
        changes.observed(&state, &clock);
        assert_eq!(subscription.try_next(), None);
        state.recording = false;
        state.completed = 1;
        changes.observed(&state, &clock);
        assert_eq!(subscription.try_next(), Some(()));
        changes.observed(&state, &clock);
        assert_eq!(subscription.try_next(), None);
        assert!(changes.last.lock().unwrap().cutoff.is_none());
    }

    #[tokio::test]
    async fn a_recording_limit_wakes_the_observer_once_and_input_never_extends_it() {
        let fake = Arc::new(FakeRuntimeClock::new(0));
        let clock: SharedClock = fake.clone();
        let changes = Updates::default();
        let mut subscription = changes.signal.changes(None);
        let mut state = Activity { recording: true, completed: 0, max_duration: Duration::from_nanos(100) };
        changes.observed(&state, &clock);
        fake.wait_for_sleep_until(100).await;
        fake.advance_to(50);
        changes.observed(&state, &clock);
        assert_eq!(subscription.try_next(), None);
        fake.advance_to(100);
        assert_eq!(subscription.next().await, Some(()));
        changes.observed(&state, &clock);
        assert!(changes.last.lock().unwrap().cutoff.as_ref().unwrap().is_finished());
        state.recording = false;
        changes.observed(&state, &clock);
        assert!(changes.last.lock().unwrap().cutoff.is_none());
        state.recording = true;
        changes.observed(&state, &clock);
        fake.wait_for_sleep_until(200).await;
        changes.reset();
        assert!(changes.last.lock().unwrap().cutoff.is_none());
    }
}
