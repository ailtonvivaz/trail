//! Where the Emulators this daemon starts play on a Linux computer, and the microphone they hear.

use std::sync::Arc;

use trail_android_tools::AndroidEmulatorSoundOutputProvider;
use trail_base::{DeviceNamespace, SharedClock};
use trail_daemon_application::{DaemonSoundOutputs, SoundOutputProviders};
use trail_linux_sound::{LinuxHostMicrophone, LinuxHostSoundOutputs, LinuxSoundPlayer};
use trail_tools::{HostMicrophone, SoundOutputProvider};

/// Without a sound server Trail has nothing to play on, and each Emulator plays its own sound.
pub(super) fn plays_emulators() -> bool {
    trail_linux_sound::is_available()
}

pub(super) fn sound_outputs(owner: &str, clock: SharedClock) -> DaemonSoundOutputs {
    let emulators: Arc<dyn SoundOutputProvider> = Arc::new(AndroidEmulatorSoundOutputProvider::new(
        owner,
        Box::new(trail_host::process::environment_contains),
        Box::new(|output| Arc::new(LinuxSoundPlayer::new(output))),
        clock,
    ));
    DaemonSoundOutputs {
        provider: Arc::new(SoundOutputProviders::new([(DeviceNamespace::AndroidEmulator, emulators)])),
        host: Arc::new(LinuxHostSoundOutputs::start()),
    }
}

pub(super) fn host_microphone() -> Option<Arc<dyn HostMicrophone>> {
    trail_linux_sound::is_available().then(|| Arc::new(LinuxHostMicrophone::start()) as Arc<dyn HostMicrophone>)
}
