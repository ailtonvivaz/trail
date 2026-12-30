//! The microphone sources of an app instance, behind the provider every device uses.
use super::{Activity, Input};
use crate::{Feature, InstanceControl, Instances, SimulationEvents, connection::Connection, unavailable};
use async_trait::async_trait;
use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;
use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_session::DeviceSessionAccess;
use trail_tools::{
    MicrophoneEventSink, MicrophoneProvider, MicrophoneProviderEvent as Event, MicrophoneRenderer, MicrophoneSelection,
};

/// An app opens its recorder after the tap that asked for it is over: look once more by then.
const RECORDER_START: Duration = Duration::from_millis(500);

pub(crate) struct Target {
    pub app: String,
    pub control: Arc<dyn InstanceControl>,
    pub events: Arc<SimulationEvents>,
    pub clock: SharedClock,
}

impl Target {
    async fn activity(&self) -> TrailResult<Activity> {
        let simulation = self.control.simulation().ok_or_else(|| unavailable("get_microphone"))?;
        let activity = simulation.microphone().await?;
        self.events.microphone.observed(&activity, &self.clock);
        Ok(activity)
    }

    /// Reports the app's recordings, in order, until the source is replaced or the app ends.
    async fn follow(self, report: MicrophoneEventSink) {
        let mut changes = self.events.microphone.signal.changes(None);
        let mut seen = None;
        let mut starting = false;
        loop {
            match self.activity().await {
                Ok(activity) => {
                    let current = (activity.recording, activity.completed);
                    recordings(seen.unwrap_or((false, activity.completed)), current)
                        .into_iter()
                        .for_each(|event| report(event));
                    seen = Some(current);
                }
                Err(error) => crate::registry::LOG
                    .debug("Could not read the app recorder", &[("error.code", LogValue::public(error.code))]),
            }
            tokio::select! {
                () = self.control.ended().cancelled_owned() => return,
                change = changes.next() => match change {
                    Some(()) => starting = true,
                    None => return,
                },
                () = self.clock.sleep_for(RECORDER_START), if starting => starting = false,
            }
        }
    }
}

/// The recordings between two readings of the recorder. The count starts over when the app does.
fn recordings(before: (bool, u64), now: (bool, u64)) -> Vec<Event> {
    let finished = Event::Finished { duration: None };
    let mut events = Vec::new();
    let (mut recording, mut completed) = before;
    if now.1 < completed {
        if recording {
            events.push(finished);
        }
        (recording, completed) = (false, 0);
    }
    for _ in completed..now.1 {
        if !recording {
            events.push(Event::Started);
        }
        events.push(finished);
        recording = false;
    }
    match (recording, now.0) {
        (false, true) => events.push(Event::Started),
        // The app discarded what it was recording.
        (true, false) => events.push(finished),
        _ => {}
    }
    events
}

pub struct InstanceMicrophoneProvider {
    instances: Arc<Instances>,
    /// Without one the host renders no audio: the app can only hear silence.
    renderer: Option<Arc<dyn MicrophoneRenderer>>,
    followers: Mutex<HashMap<DeviceId, OwnedTask<()>>>,
}

impl InstanceMicrophoneProvider {
    pub fn new(instances: Arc<Instances>, renderer: Option<Arc<dyn MicrophoneRenderer>>) -> Self {
        Self { instances, renderer, followers: Mutex::default() }
    }

    fn followers(&self) -> MutexGuard<'_, HashMap<DeviceId, OwnedTask<()>>> {
        self.followers.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn input(
        &self,
        selection: &MicrophoneSelection,
        cancelled: &CancellationToken,
        on_event: &MicrophoneEventSink,
    ) -> TrailResult<Input> {
        if selection.source == "silence" {
            return Ok(Input::Silence);
        }
        let renderer = self.renderer.as_ref().ok_or_else(|| unavailable("set_microphone"))?;
        let pcm = tokio::select! {
            pcm = renderer.render(selection) => pcm?,
            () = cancelled.cancelled() => return Err(cancellation()),
        };
        on_event(Event::Prepared { duration: (pcm.len() / 2) as f64 / 48_000.0 });
        Ok(Input::Clip { pcm: pcm.into(), repeat: selection.r#loop == Some(true) })
    }
}

fn cancellation() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The microphone change was cancelled.")
}

#[async_trait]
impl MicrophoneProvider for InstanceMicrophoneProvider {
    /// No source of an app instance is the host's own microphone.
    fn permission(&self) -> String {
        "unavailable".to_owned()
    }

    fn supported_sources(&self, device_id: &DeviceId) -> Vec<String> {
        if self.instances.microphone_target(device_id).is_none() {
            return Vec::new();
        }
        let mut sources = Vec::new();
        if let Some(renderer) = &self.renderer {
            sources.push("file");
            if !renderer.device_speaks() {
                sources.push("speech");
            }
        }
        sources.push("silence");
        sources.into_iter().map(str::to_owned).collect()
    }

    async fn set(
        &self,
        selection: &MicrophoneSelection,
        access: &DeviceSessionAccess,
        cancelled: &CancellationToken,
        on_event: MicrophoneEventSink,
    ) -> TrailResult<()> {
        let device_id = access.device_id();
        let target = self.instances.microphone_target(device_id).ok_or_else(|| unavailable("set_microphone"))?;
        if selection.application_id.as_ref() != Some(&target.app) {
            return Err(TrailError::new(
                TrailErrorCode::ApplicationNotInstalled,
                "This instance runs a different application.",
            ));
        }
        let input = self.input(selection, cancelled, &on_event).await?;
        if cancelled.is_cancelled() {
            return Err(cancellation());
        }
        access
            .with_platform_connection(|connection: Arc<Connection>| async move {
                connection.ready()?;
                connection.service(Feature::MicrophoneSource)?.play_microphone(input).await
            })
            .await?;
        // Silence plays nothing and reports nothing.
        let follower = (selection.source != "silence").then(|| OwnedTask::spawn(target.follow(on_event)));
        let mut followers = self.followers();
        followers.remove(device_id);
        followers.extend(follower.map(|task| (device_id.clone(), task)));
        Ok(())
    }

    async fn stop(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.followers().remove(device_id);
        // A discarded app took its source along.
        let Some(target) = self.instances.microphone_target(device_id) else { return Ok(()) };
        let simulation = target.control.simulation().ok_or_else(|| unavailable("set_microphone"))?;
        simulation.play_microphone(Input::TestSignal).await
    }

    async fn discard(&self, device_id: &DeviceId) {
        self.followers().remove(device_id);
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[test]
    fn each_recording_is_reported_once_even_between_readings_and_after_a_relaunch() {
        let finished = Event::Finished { duration: None };
        for (before, now, expected) in [
            ((false, 0), (false, 0), vec![]),
            ((false, 0), (true, 0), vec![Event::Started]),
            ((true, 0), (true, 0), vec![]),
            ((true, 0), (false, 1), vec![finished]),
            ((true, 0), (false, 0), vec![finished]),
            ((false, 1), (false, 2), vec![Event::Started, finished]),
            ((true, 1), (true, 2), vec![finished, Event::Started]),
            ((true, 3), (false, 0), vec![finished]),
            ((false, 3), (true, 1), vec![Event::Started, finished, Event::Started]),
        ] {
            assert_eq!(recordings(before, now), expected, "{before:?} {now:?}");
        }
    }
}
