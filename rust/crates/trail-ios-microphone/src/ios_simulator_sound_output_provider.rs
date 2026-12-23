//! Routes a simulator's output on the Mac. Silence is Trail No Sound, the driver's output nobody
//! hears: recordings read the simulator's processes, so they keep the sound.

use std::collections::HashSet;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{Buffering, DeviceId, EventStream, OwnedTask, SharedClock, TrailResult, event_stream};
use trail_ios_stream::{IosSimulatorSoundProcesses, IosSimulatorSoundRoute, IosSimulatorSoundRouting};
use trail_logging::LogValue;
use trail_tools::{
    SoundOutputActivity, SoundOutputDestination, SoundOutputProvider, SoundOutputRoute, SoundOutputSupport,
};

use crate::{LOG, TrailMicrophoneDriver};

type RouteOf = Box<dyn Fn(&str) -> Arc<dyn IosSimulatorSoundRouting> + Send + Sync>;

pub struct IosSimulatorSoundOutputProvider {
    route: RouteOf,
    has_driver: Box<dyn Fn() -> bool + Send + Sync>,
    clock: SharedClock,
    /// Simulators playing into the silent output, where the driver reports their level.
    silenced: Arc<Mutex<HashSet<DeviceId>>>,
}

fn lock(silenced: &Mutex<HashSet<DeviceId>>) -> MutexGuard<'_, HashSet<DeviceId>> {
    silenced.lock().unwrap_or_else(PoisonError::into_inner)
}

impl IosSimulatorSoundOutputProvider {
    pub fn new(clock: SharedClock) -> Self {
        Self::with_route(
            Box::new(|udid| Arc::new(IosSimulatorSoundRoute::new(udid))),
            Box::new(|| TrailMicrophoneDriver::silent_device().is_some()),
            clock,
        )
    }

    fn with_route(route: RouteOf, has_driver: Box<dyn Fn() -> bool + Send + Sync>, clock: SharedClock) -> Self {
        Self { route, has_driver, clock, silenced: Arc::default() }
    }
}

#[async_trait]
impl SoundOutputProvider for IosSimulatorSoundOutputProvider {
    async fn support(&self, _device_id: &DeviceId) -> SoundOutputSupport {
        SoundOutputSupport { unsupported: None, needs_driver: !(self.has_driver)() }
    }

    async fn apply(
        &self,
        destination: &SoundOutputDestination,
        saved: Option<&SoundOutputRoute>,
        device_id: &DeviceId,
    ) -> TrailResult<Option<SoundOutputRoute>> {
        let gives_back = *destination == SoundOutputDestination::Original;
        // Nothing of Trail's on the device: its output is not Trail's to touch.
        if gives_back && saved.is_none() {
            return Ok(None);
        }
        let simulator = (self.route)(device_id.native_identifier());
        let current = simulator.current().await?;
        // Someone chose another output after Trail did: that is the one to go back to.
        let original = match saved {
            Some(saved) if saved.selected == current => saved.original.clone(),
            _ => current.clone(),
        };
        let wanted = match destination {
            SoundOutputDestination::Original => original.clone(),
            SoundOutputDestination::System => IosSimulatorSoundRoute::SYSTEM_DEFAULT.to_owned(),
            SoundOutputDestination::Device { id } => id.clone(),
            SoundOutputDestination::Silent => TrailMicrophoneDriver::SILENT_UID.to_owned(),
        };
        if current != wanted {
            simulator.select(&wanted).await?;
        }
        {
            let mut silenced = lock(&self.silenced);
            if *destination == SoundOutputDestination::Silent {
                silenced.insert(device_id.clone());
            } else {
                silenced.remove(device_id);
            }
        }
        if gives_back {
            return Ok(None);
        }
        // The silent output left by a Trail that lost track of it is nobody's choice.
        let original = if original == TrailMicrophoneDriver::SILENT_UID {
            IosSimulatorSoundRoute::SYSTEM_DEFAULT.to_owned()
        } else {
            original
        };
        Ok(Some(SoundOutputRoute { original, selected: wanted }))
    }

    /// Core Audio has no notification for a level: it is read while someone listens, ten times a
    /// second while there is sound and less often when there is none.
    fn activity(&self, device_id: &DeviceId) -> EventStream<SoundOutputActivity> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let (clock, silenced, device_id) = (self.clock.clone(), self.silenced.clone(), device_id.clone());
        let readings = sender.clone();
        let reader = OwnedTask::spawn(async move {
            let mut processes = None;
            loop {
                let is_silenced = lock(&silenced).contains(&device_id);
                let udid = device_id.native_identifier().to_owned();
                // The process table and Core Audio answer synchronously.
                let read = tokio::task::spawn_blocking(move || {
                    let processes = processes
                        .filter(|processes: &IosSimulatorSoundProcesses| processes.is_running(&udid))
                        .or_else(|| IosSimulatorSoundProcesses::of(&udid));
                    (processes, read(processes, is_silenced))
                });
                let reading = match read.await {
                    Ok((found, reading)) => {
                        processes = found;
                        reading
                    }
                    Err(error) => {
                        LOG.debug("Could not read a simulator's sound", &[("error", LogValue::error(&error))]);
                        return;
                    }
                };
                readings.send(reading);
                clock.sleep_for(pause_after(&reading)).await;
            }
        });
        sender.on_termination(move |_| drop(reader));
        stream
    }

    async fn stopped(&self, device_id: &DeviceId) {
        lock(&self.silenced).remove(device_id);
    }
}

fn pause_after(reading: &SoundOutputActivity) -> Duration {
    let is_quiet = reading.heard_ago.is_none_or(|ago| ago > 2.0);
    match reading.level {
        None => Duration::from_secs(1),
        Some(_) if is_quiet => Duration::from_millis(300),
        Some(_) => Duration::from_millis(100),
    }
}

fn read(processes: Option<IosSimulatorSoundProcesses>, is_silenced: bool) -> SoundOutputActivity {
    let Some(processes) = processes else { return SoundOutputActivity::default() };
    if !is_silenced {
        // Heard on the Mac: its level would need the recording permission, that it plays does not.
        return SoundOutputActivity { level: None, heard_ago: processes.is_playing().then_some(0.0) };
    }
    let mut level = 0.0_f64;
    let mut heard_ago: Option<f64> = None;
    for played in TrailMicrophoneDriver::silent_levels().iter().filter(|level| processes.contains(level.pid)) {
        level = level.max(played.peak);
        heard_ago = Some(heard_ago.map_or(played.heard_ago, |known| known.min(played.heard_ago)));
    }
    SoundOutputActivity { level: Some(level), heard_ago }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use trail_base::{ContinuousRuntimeClock, DeviceNamespace};

    use super::*;
    use crate::SilentOutputLevel;

    const SILENT: &str = TrailMicrophoneDriver::SILENT_UID;

    struct Simulator {
        output: Mutex<String>,
        writes: Mutex<Vec<String>>,
    }

    #[async_trait]
    impl IosSimulatorSoundRouting for Simulator {
        async fn current(&self) -> TrailResult<String> {
            Ok(self.output.lock().unwrap().clone())
        }

        async fn select(&self, uid: &str) -> TrailResult<()> {
            uid.clone_into(&mut self.output.lock().unwrap());
            self.writes.lock().unwrap().push(uid.to_owned());
            Ok(())
        }
    }

    /// Applies `destination` to a simulator playing on `output`: the route left and what was
    /// written.
    async fn applied(
        output: &str,
        saved: Option<SoundOutputRoute>,
        destination: SoundOutputDestination,
    ) -> (Option<SoundOutputRoute>, Vec<String>) {
        let simulator = Arc::new(Simulator { output: Mutex::new(output.to_owned()), writes: Mutex::default() });
        let routed = simulator.clone();
        let provider = IosSimulatorSoundOutputProvider::with_route(
            Box::new(move |_| routed.clone()),
            Box::new(|| true),
            ContinuousRuntimeClock::shared(),
        );
        let device = DeviceId::new(DeviceNamespace::IosSimulator, "simulation").unwrap();
        let route = provider.apply(&destination, saved.as_ref(), &device).await.unwrap();
        let writes = simulator.writes.lock().unwrap().clone();
        (route, writes)
    }

    fn silenced(original: &str) -> SoundOutputRoute {
        SoundOutputRoute { original: original.to_owned(), selected: SILENT.to_owned() }
    }

    #[tokio::test]
    async fn only_what_trail_selected_is_undone() {
        use SoundOutputDestination::{Original, Silent};
        let system = IosSimulatorSoundRoute::SYSTEM_DEFAULT;
        assert_eq!(applied("usb", None, Silent).await, (Some(silenced("usb")), vec![SILENT.to_owned()]));
        assert_eq!(applied(SILENT, Some(silenced("usb")), Original).await, (None, vec!["usb".to_owned()]));
        assert_eq!(applied("usb", None, Original).await, (None, vec![]));
        assert_eq!(applied("headphones", Some(silenced("usb")), Original).await, (None, vec![]));
        assert_eq!(applied(SILENT, None, Silent).await, (Some(silenced(system)), vec![]));
    }

    #[test]
    fn levels_join_a_process_clients_and_leave_out_the_ones_that_never_played() {
        let client = |entries: &[(&str, f64)]| {
            entries.iter().map(|(key, value)| ((*key).to_owned(), *value)).collect::<HashMap<_, _>>()
        };
        let clients = [
            client(&[("pid", 7.0), ("peak", 0.2), ("heard", 3.0)]),
            client(&[("pid", 7.0), ("peak", 0.6), ("heard", 0.1)]),
            client(&[("pid", 9.0), ("peak", 0.0)]),
        ];
        assert_eq!(SilentOutputLevel::by_process(&clients), [SilentOutputLevel { pid: 7, peak: 0.6, heard_ago: 0.1 }]);
    }
}
