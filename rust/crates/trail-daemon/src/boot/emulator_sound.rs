//! Where the Emulators this daemon starts play on a computer whose outputs Trail reaches by itself,
//! and the microphone they hear.

use std::sync::Arc;

use trail_android_tools::AndroidEmulatorSoundOutputProvider;
use trail_base::{DeviceNamespace, SharedClock};
use trail_daemon_application::{DaemonSoundOutputs, SoundOutputProviders};
#[cfg(target_os = "linux")]
use trail_linux_sound as system_sound;
use trail_tools::{HostMicrophone, SoundOutputProvider};
#[cfg(windows)]
use trail_windows_sound as system_sound;

/// Without a sound server Trail has nothing to play on, and each Emulator plays its own sound.
pub(super) fn plays_emulators() -> bool {
    system_sound::is_available()
}

pub(super) fn sound_outputs(owner: &str, clock: SharedClock) -> DaemonSoundOutputs {
    let emulators: Arc<dyn SoundOutputProvider> = Arc::new(AndroidEmulatorSoundOutputProvider::new(
        owner,
        Box::new(trail_host::process::environment_contains),
        Box::new(|output| Arc::new(system_sound::sound_player(output))),
        clock,
    ));
    DaemonSoundOutputs {
        provider: Arc::new(SoundOutputProviders::new([(DeviceNamespace::AndroidEmulator, emulators)])),
        host: Arc::new(system_sound::host_sound_outputs()),
    }
}

#[cfg(target_os = "linux")]
pub(super) fn host_microphone() -> Option<Arc<dyn HostMicrophone>> {
    system_sound::is_available().then(|| Arc::new(system_sound::host_microphone()) as Arc<dyn HostMicrophone>)
}

#[cfg(windows)]
pub(super) fn host_microphone() -> Option<Arc<dyn HostMicrophone>> {
    None
}
