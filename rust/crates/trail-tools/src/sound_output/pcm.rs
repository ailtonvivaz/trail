//! Playback, routing and metering for devices that deliver PCM to Trail.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use super::{SoundOutputActivity, SoundOutputDestination, SoundOutputProvider, SoundOutputRoute, SoundOutputSupport};
use async_trait::async_trait;
use trail_base::{Buffering, DeviceId, EventStream, OwnedTask, SharedClock, TrailResult, event_stream};
use trail_logging::{Area, LogValue, Logger};

use super::SoundOutputMeter;

static LOG: Logger = Logger::new(Area::Tools, "sound-output");

const METER_INTERVAL: Duration = Duration::from_millis(100);
const RETRY_INTERVAL: Duration = Duration::from_secs(2);

/// Something that plays 48 kHz stereo signed 16-bit PCM on the host.
pub trait SoundPlaying: Send + Sync {
    fn play(&self, pcm: &[u8]);
    /// Nothing plays after it returns.
    fn stop(&self);
}

/// Opens an output by its ID; `None` is the host's current one.
pub type SoundPlayerFactory = Box<dyn Fn(Option<&str>) -> Arc<dyn SoundPlaying> + Send + Sync>;

/// A device with a private live PCM stream, independent of its recording.
#[async_trait]
pub trait PcmSource: Send + Sync {
    fn support(&self, device_id: &DeviceId) -> SoundOutputSupport;

    /// Hands every block of the device's sound to `hear` until the device stops sending.
    async fn follow(
        &self,
        device_id: &DeviceId,
        hear: &(dyn for<'pcm> Fn(&'pcm [u8]) + Send + Sync),
    ) -> TrailResult<()>;
}

#[derive(Default)]
struct Playback {
    player: Option<Arc<dyn SoundPlaying>>,
    listener: Option<OwnedTask<()>>,
    meter: SoundOutputMeter,
}

type Device = Arc<Mutex<Playback>>;

fn lock<T>(value: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every update leaves the value consistent.
    value.lock().unwrap_or_else(PoisonError::into_inner)
}

pub struct PcmSoundOutputProvider {
    sound: Arc<dyn PcmSource>,
    player: SoundPlayerFactory,
    clock: SharedClock,
    devices: Mutex<HashMap<DeviceId, Device>>,
}

impl PcmSoundOutputProvider {
    pub fn new(sound: Arc<dyn PcmSource>, player: SoundPlayerFactory, clock: SharedClock) -> Self {
        Self { sound, player, clock, devices: Mutex::default() }
    }

    /// Reconnect when a restarting device replaces its endpoint.
    async fn follow(
        sound: Arc<dyn PcmSource>,
        clock: SharedClock,
        device_id: DeviceId,
        device: std::sync::Weak<Mutex<Playback>>,
    ) {
        let hear = |pcm: &[u8]| {
            let Some(device) = device.upgrade() else { return };
            let mut playback = lock(&device);
            playback.meter.hear(pcm, clock.now());
            // Serialize enqueue with replacing the player. No late packet may undo a mute.
            if let Some(player) = &playback.player {
                player.play(pcm);
            }
        };
        loop {
            if let Err(error) = sound.follow(&device_id, &hear).await {
                LOG.debug("A device's sound is not available now", &[("error", LogValue::error(&error))]);
            }
            clock.sleep_for(RETRY_INTERVAL).await;
        }
    }
}

#[async_trait]
impl SoundOutputProvider for PcmSoundOutputProvider {
    async fn support(&self, device_id: &DeviceId) -> SoundOutputSupport {
        self.sound.support(device_id)
    }

    async fn apply(
        &self,
        destination: &SoundOutputDestination,
        _route: Option<&SoundOutputRoute>,
        device_id: &DeviceId,
    ) -> TrailResult<Option<SoundOutputRoute>> {
        let device = lock(&self.devices).entry(device_id.clone()).or_default().clone();
        let player = match destination {
            SoundOutputDestination::Original | SoundOutputDestination::System => Some((self.player)(None)),
            SoundOutputDestination::Device { id } => Some((self.player)(Some(id))),
            SoundOutputDestination::Silent => None,
        };
        let old = {
            let mut playback = lock(&device);
            if playback.listener.is_none() {
                playback.listener = Some(OwnedTask::spawn(Self::follow(
                    self.sound.clone(),
                    self.clock.clone(),
                    device_id.clone(),
                    Arc::downgrade(&device),
                )));
            }
            std::mem::replace(&mut playback.player, player)
        };
        if let Some(old) = old {
            old.stop();
        }
        // The device keeps no route. Trail alone plays this stream.
        Ok(None)
    }

    fn activity(&self, device_id: &DeviceId) -> EventStream<SoundOutputActivity> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let Some(device) = lock(&self.devices).get(device_id).cloned() else {
            sender.send(SoundOutputActivity::default());
            return stream;
        };
        let (clock, readings) = (self.clock.clone(), sender.clone());
        let reader = OwnedTask::spawn(async move {
            loop {
                let reading = lock(&device).meter.reading(clock.now());
                readings.send(reading);
                clock.sleep_for(METER_INTERVAL).await;
            }
        });
        sender.on_termination(move |_| drop(reader));
        stream
    }

    async fn stopped(&self, device_id: &DeviceId) {
        let Some(device) = lock(&self.devices).remove(device_id) else { return };
        let (listener, player) = {
            let mut playback = lock(&device);
            (playback.listener.take(), playback.player.take())
        };
        drop(listener);
        if let Some(player) = player {
            player.stop();
        }
    }
}

#[cfg(test)]
mod tests {
    use trail_base::{ContinuousRuntimeClock, DeviceNamespace};

    use super::*;

    struct OnePacket;

    #[async_trait]
    impl PcmSource for OnePacket {
        fn support(&self, _: &DeviceId) -> SoundOutputSupport {
            SoundOutputSupport::default()
        }

        async fn follow(&self, _: &DeviceId, hear: &(dyn for<'pcm> Fn(&'pcm [u8]) + Send + Sync)) -> TrailResult<()> {
            loop {
                hear(&[0, 64]);
                tokio::task::yield_now().await;
            }
        }
    }

    #[derive(Default)]
    struct Played(tokio::sync::Notify, Mutex<bool>);

    impl SoundPlaying for Played {
        fn play(&self, _: &[u8]) {
            self.0.notify_one();
        }

        fn stop(&self) {
            *self.1.lock().unwrap() = true;
        }
    }

    #[tokio::test]
    async fn silence_stops_the_player_and_the_level_is_still_heard() {
        let played = Arc::new(Played::default());
        let opened = played.clone();
        let provider = PcmSoundOutputProvider::new(
            Arc::new(OnePacket),
            Box::new(move |_| opened.clone()),
            ContinuousRuntimeClock::shared(),
        );
        let device = DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel").unwrap();
        provider.apply(&SoundOutputDestination::System, None, &device).await.unwrap();
        played.0.notified().await;
        provider.apply(&SoundOutputDestination::Silent, None, &device).await.unwrap();
        assert!(*played.1.lock().unwrap());
        assert_eq!(provider.activity(&device).next().await.unwrap().level, Some(0.5));
        provider.stopped(&device).await;
    }
}
