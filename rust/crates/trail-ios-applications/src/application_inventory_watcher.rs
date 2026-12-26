use std::path::Path;

use trail_base::EventStream;
use trail_ios_toolchain::default_ios_simulator_device_set;

use crate::folder_watch::ios_simulator_folder_changes;

/// "An application was installed or removed" on a Simulator, from the host folder its bundles
/// live in (`data/Containers/Bundle/Application`, one folder per installed app); no process is
/// spawned. Until the folder exists (no app installed yet) its nearest existing ancestor inside
/// the device folder is watched.
pub struct IosSimulatorApplicationInventoryWatcher;

impl IosSimulatorApplicationInventoryWatcher {
    pub fn changes(udid: &str) -> EventStream<()> {
        Self::changes_in(&default_ios_simulator_device_set().join(udid))
    }

    pub(crate) fn changes_in(device: &Path) -> EventStream<()> {
        ios_simulator_folder_changes(&device.join("data/Containers/Bundle/Application"), device, || true)
    }
}
