//! The Emulator is started without an output of its own (`AndroidEmulatorHostSound`) and sends its
//! sound over gRPC, which recordings also read: silence here never reaches them, and the device's
//! own volume is never touched.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_android::emulator::endpoint::{ControlEndpoint, endpoint_for_avd, process_is_alive};
use trail_android_control::{AndroidEmulatorConnection, AndroidEmulatorControlling};
use trail_android_emulator::{AndroidEmulatorHostSound, emulator_discovery_directory};
use trail_base::{
    Buffering, DeviceId, EventStream, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult, event_stream,
};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{
    SoundOutputActivity, SoundOutputDestination, SoundOutputProvider, SoundOutputRoute, SoundOutputSupport,
    SoundOutputUnsupported,
};

use super::SoundOutputMeter;

static LOG: Logger = Logger::new(Area::Android, "sound-output");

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

/// Whether the process was started with the entry (`NAME=value`) in its environment.
pub type ProcessEnvironmentReader = Box<dyn Fn(u32, &str) -> bool + Send + Sync>;

/// Where the sound of a running Emulator comes from.
#[async_trait]
trait EmulatorSound: Send + Sync {
    /// Whether this Trail started the Emulator, so its sound is this Trail's to play.
    fn is_owned(&self, device_id: &DeviceId) -> bool;

    /// Hands every block of the device's sound to `hear` until the device stops sending.
    async fn follow(
        &self,
        device_id: &DeviceId,
        hear: &(dyn for<'pcm> Fn(&'pcm [u8]) + Send + Sync),
    ) -> TrailResult<()>;
}

struct LiveEmulatorSound {
    /// What the environment of an Emulator this Trail started has.
    ownership: String,
    environment: ProcessEnvironmentReader,
}

fn endpoint(device_id: &DeviceId) -> Option<ControlEndpoint> {
    endpoint_for_avd(device_id.native_identifier(), &emulator_discovery_directory()?, &process_is_alive)
}

#[async_trait]
impl EmulatorSound for LiveEmulatorSound {
    fn is_owned(&self, device_id: &DeviceId) -> bool {
        endpoint(device_id).is_none_or(|endpoint| (self.environment)(endpoint.process_id, &self.ownership))
    }

    async fn follow(
        &self,
        device_id: &DeviceId,
        hear: &(dyn for<'pcm> Fn(&'pcm [u8]) + Send + Sync),
    ) -> TrailResult<()> {
        let endpoint = endpoint(device_id).ok_or_else(|| {
            TrailError::new(TrailErrorCode::DeviceNotReady, "The emulator is still starting.").retryable(true)
        })?;
        let connection = AndroidEmulatorConnection::new(&endpoint)?;
        let mut packets = connection.audio_packets();
        let ended = loop {
            match packets.next().await {
                Ok(Some(packet)) => hear(&packet.pcm),
                Ok(None) => break Ok(()),
                Err(error) => break Err(error),
            }
        };
        connection.close().await;
        ended
    }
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

pub struct AndroidEmulatorSoundOutputProvider {
    sound: Arc<dyn EmulatorSound>,
    player: SoundPlayerFactory,
    clock: SharedClock,
    devices: Mutex<HashMap<DeviceId, Device>>,
}

impl AndroidEmulatorSoundOutputProvider {
    /// `owner` is the name the launcher starts Emulators with.
    pub fn new(
        owner: &str,
        environment: ProcessEnvironmentReader,
        player: SoundPlayerFactory,
        clock: SharedClock,
    ) -> Self {
        let ownership = AndroidEmulatorHostSound::owned_by(owner);
        Self::with_sound(Arc::new(LiveEmulatorSound { ownership, environment }), player, clock)
    }

    fn with_sound(sound: Arc<dyn EmulatorSound>, player: SoundPlayerFactory, clock: SharedClock) -> Self {
        Self { sound, player, clock, devices: Mutex::default() }
    }

    /// Reads the device's sound until it stops. The endpoint may not be there yet while the device
    /// boots, and ends when it restarts: both try again.
    async fn follow(sound: Arc<dyn EmulatorSound>, clock: SharedClock, device_id: DeviceId, device: Device) {
        let hear = |pcm: &[u8]| {
            let player = {
                let mut playback = lock(&device);
                playback.meter.hear(pcm, clock.now());
                playback.player.clone()
            };
            if let Some(player) = player {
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
impl SoundOutputProvider for AndroidEmulatorSoundOutputProvider {
    async fn support(&self, device_id: &DeviceId) -> SoundOutputSupport {
        if self.sound.is_owned(device_id) {
            SoundOutputSupport::default()
        } else {
            SoundOutputSupport::unsupported(SoundOutputUnsupported::StartedOutsideTrail)
        }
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
                    device.clone(),
                )));
            }
            std::mem::replace(&mut playback.player, player)
        };
        if let Some(old) = old {
            old.stop();
        }
        // The Emulator keeps nothing: its sound plays only while Trail plays it.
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
    impl EmulatorSound for OnePacket {
        fn is_owned(&self, _: &DeviceId) -> bool {
            true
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
        let provider = AndroidEmulatorSoundOutputProvider::with_sound(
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
