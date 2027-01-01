//! The input belongs to the app process. Choosing or observing it never opens a host device.
mod provider;
pub use provider::InstanceMicrophoneProvider;
pub(crate) use provider::Target;

use super::{Connection, Feature};
use std::sync::{Arc, Mutex, PoisonError};
use trail_base::{ChangeSignal, OwnedTask, SharedClock, TrailResult};
use trail_session::DeviceSessionAccess;
use trail_tools::MicrophoneState;

/// What an app records.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Input {
    /// The engine's own signal, which every app starts with.
    #[default]
    TestSignal,
    Silence,
    /// Headerless mono signed 16-bit PCM at 48 kHz, heard from its start by each recording.
    Clip {
        pcm: Arc<[u8]>,
        repeat: bool,
    },
}

#[derive(Clone, Copy, Debug)]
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

/// `observed` of the app's recorder under the source chosen for it, if any.
pub fn with_choice(observed: MicrophoneState, chosen: MicrophoneState) -> MicrophoneState {
    if chosen.unsupported_reason.is_some() {
        return observed;
    }
    if chosen.selection.is_none() {
        return MicrophoneState {
            supported_sources: chosen.supported_sources,
            history: chosen.history,
            pending: chosen.pending,
            ..observed
        };
    }
    MicrophoneState { injecting: observed.injecting, ..chosen }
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

    #[test]
    fn a_chosen_source_replaces_the_test_signal_but_never_the_apps_own_recorder() {
        let state = |source: &str| MicrophoneState {
            device_id: "ios-instance:one".into(),
            supported_sources: Vec::new(),
            unsupported_reason: None,
            source: source.into(),
            application_id: None,
            injecting: false,
            completed_recordings: None,
            pending: false,
            permission: "unavailable".into(),
            history: Vec::new(),
            level: None,
            selection: None,
            audio_duration: None,
            inputs: Vec::new(),
            default_input: None,
        };
        let observed = MicrophoneState { injecting: true, completed_recordings: Some(2), ..state("testSignal") };
        let unsupported = MicrophoneState { unsupported_reason: Some("unavailable".into()), ..state("unsupported") };
        assert_eq!(with_choice(observed.clone(), unsupported), observed);
        let sources = vec!["file".to_owned(), "silence".to_owned()];
        let off = MicrophoneState { supported_sources: sources.clone(), ..state("off") };
        let untouched = MicrophoneState { supported_sources: sources.clone(), ..observed.clone() };
        assert_eq!(with_choice(observed.clone(), off), untouched);
        let chosen = MicrophoneState {
            supported_sources: sources,
            selection: Some(trail_tools::MicrophoneSelection::of("silence", Some("com.example.app"))),
            ..state("silence")
        };
        assert_eq!(with_choice(observed, chosen.clone()), MicrophoneState { injecting: true, ..chosen });
    }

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
