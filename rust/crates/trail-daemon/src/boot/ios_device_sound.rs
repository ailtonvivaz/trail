//! CoreMediaIO delivers the device's sound with its pictures. Choosing an output here never
//! starts a capture. Only the open USB stream has a monitor, shared by all its viewers.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{Buffering, DeviceId, EventStream, OwnedTask, SharedClock, TrailResult, event_stream};
use trail_ios_device::IosDeviceSoundMonitor;
use trail_tools::{
    SoundOutputActivity, SoundOutputDestination, SoundOutputMeter, SoundOutputProvider, SoundOutputRoute,
    SoundOutputSupport,
};
use trail_tools::{SoundPlayerFactory, SoundPlaying};

#[derive(Default)]
struct Playback {
    destination: Option<SoundOutputDestination>,
    player: Option<Arc<dyn SoundPlaying>>,
    meter: SoundOutputMeter,
    stream: Option<Arc<()>>,
}

fn lock<T>(value: &Mutex<T>) -> MutexGuard<'_, T> {
    value.lock().unwrap_or_else(PoisonError::into_inner)
}

pub(super) struct IosDeviceSound {
    clock: SharedClock,
    player: SoundPlayerFactory,
    devices: Mutex<HashMap<DeviceId, Arc<Mutex<Playback>>>>,
}

impl IosDeviceSound {
    pub(super) fn new(clock: SharedClock, player: SoundPlayerFactory) -> Self {
        Self { clock, player, devices: Mutex::default() }
    }

    fn device(&self, id: &DeviceId) -> Arc<Mutex<Playback>> {
        lock(&self.devices).entry(id.clone()).or_default().clone()
    }

    pub(super) fn monitor(self: &Arc<Self>, id: &DeviceId) -> IosDeviceSoundMonitor {
        let device = self.device(id);
        let stream = Arc::new(());
        let old = {
            let mut playback = lock(&device);
            playback.stream = Some(stream.clone());
            playback.player.take()
        };
        if let Some(old) = old {
            old.stop();
        }
        let monitor = Monitor { sound: self.clone(), device, stream };
        Arc::new(move |pcm| monitor.hear(pcm))
    }
}

struct Monitor {
    sound: Arc<IosDeviceSound>,
    device: Arc<Mutex<Playback>>,
    stream: Arc<()>,
}

impl Monitor {
    fn current(&self, playback: &Playback) -> bool {
        playback.stream.as_ref().is_some_and(|stream| Arc::ptr_eq(stream, &self.stream))
    }

    fn hear(&self, pcm: &[u8]) {
        let mut playback = lock(&self.device);
        if !self.current(&playback) {
            return;
        }
        playback.meter.hear(pcm, self.sound.clock.now());
        if playback.player.is_none() {
            playback.player = playback.destination.as_ref().and_then(|choice| choice.player(&self.sound.player));
        }
        if let Some(player) = &playback.player {
            player.play(pcm);
        }
    }
}

impl Drop for Monitor {
    fn drop(&mut self) {
        let mut playback = lock(&self.device);
        if self.current(&playback) {
            playback.stream = None;
            if let Some(player) = playback.player.take() {
                player.stop();
            }
        }
    }
}

#[async_trait]
impl SoundOutputProvider for IosDeviceSound {
    async fn support(&self, _: &DeviceId) -> SoundOutputSupport {
        SoundOutputSupport::default()
    }

    async fn apply(
        &self,
        destination: &SoundOutputDestination,
        _: Option<&SoundOutputRoute>,
        device_id: &DeviceId,
    ) -> TrailResult<Option<SoundOutputRoute>> {
        let device = self.device(device_id);
        let mut playback = lock(&device);
        playback.destination = Some(destination.clone());
        if let Some(player) = playback.player.take() {
            player.stop();
        }
        Ok(None)
    }

    fn activity(&self, device_id: &DeviceId) -> EventStream<SoundOutputActivity> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let device = self.device(device_id);
        let (clock, readings) = (self.clock.clone(), sender.clone());
        let reader = OwnedTask::spawn(async move {
            loop {
                let reading = lock(&device).meter.reading(clock.now());
                readings.send(reading);
                let interval = if reading.level == Some(0.0) { 300 } else { 100 };
                clock.sleep_for(Duration::from_millis(interval)).await;
            }
        });
        sender.on_termination(move |_| drop(reader));
        stream
    }

    /// The entry stays: a USB stream still open has its monitor on it, and plays again when the
    /// device comes back.
    async fn stopped(&self, device_id: &DeviceId) {
        let device = self.device(device_id);
        let mut playback = lock(&device);
        playback.destination = None;
        playback.meter = SoundOutputMeter::default();
        if let Some(player) = playback.player.take() {
            player.stop();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use trail_base::DeviceNamespace;
    use trail_base::testing::FakeRuntimeClock;

    #[derive(Debug, PartialEq)]
    enum Output {
        Open(Option<String>),
        Play(Vec<u8>),
        Stop,
    }

    #[derive(Default)]
    struct Speaker(Mutex<Vec<Output>>);

    impl SoundPlaying for Speaker {
        fn play(&self, pcm: &[u8]) {
            lock(&self.0).push(Output::Play(pcm.to_vec()));
        }

        fn stop(&self) {
            lock(&self.0).push(Output::Stop);
        }
    }

    #[tokio::test]
    async fn cmio_plays_only_the_current_stream_and_measures_while_muted() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/109
        use Output::{Open, Play, Stop};
        use SoundOutputDestination::{Device, Original, Silent};
        let id = DeviceId::new(DeviceNamespace::IosDevice, "phone").unwrap();
        let speaker = Arc::new(Speaker::default());
        let opened = speaker.clone();
        let sound = Arc::new(IosDeviceSound::new(
            Arc::new(FakeRuntimeClock::new(1)),
            Box::new(move |output| {
                lock(&opened.0).push(Open(output.map(str::to_owned)));
                opened.clone()
            }),
        ));
        sound.apply(&Original, None, &id).await.unwrap();
        assert_eq!(*lock(&speaker.0), vec![]);
        let first = sound.monitor(&id);
        first(&[1, 0, 2, 0]);
        sound.apply(&Silent, None, &id).await.unwrap();
        first(&[0, 64, 0, 0]);
        assert_eq!(
            sound.activity(&id).next().await.unwrap(),
            SoundOutputActivity { level: Some(0.5), heard_ago: Some(0.0) }
        );
        sound.apply(&Device { id: "headphones".into() }, None, &id).await.unwrap();
        first(&[3, 0, 4, 0]);
        let second = sound.monitor(&id);
        first(&[5, 0, 6, 0]);
        second(&[7, 0, 8, 0]);
        drop(first);
        second(&[9, 0, 10, 0]);
        drop(second);
        assert_eq!(
            *lock(&speaker.0),
            vec![
                Open(None),
                Play(vec![1, 0, 2, 0]),
                Stop,
                Open(Some("headphones".into())),
                Play(vec![3, 0, 4, 0]),
                Stop,
                Open(Some("headphones".into())),
                Play(vec![7, 0, 8, 0]),
                Play(vec![9, 0, 10, 0]),
                Stop,
            ]
        );
        let last = sound.monitor(&id);
        last(&[1, 0, 2, 0]);
        sound.stopped(&id).await;
        last(&[3, 0, 4, 0]);
        assert_eq!(lock(&speaker.0).last(), Some(&Stop));
        // The device came back while its USB stream stayed open.
        sound.apply(&Original, None, &id).await.unwrap();
        last(&[5, 0, 6, 0]);
        assert_eq!(lock(&speaker.0).last(), Some(&Play(vec![5, 0, 6, 0])));
    }
}
