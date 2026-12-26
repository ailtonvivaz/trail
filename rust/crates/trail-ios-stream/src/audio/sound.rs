//! Whether a booted simulator still has sound. A simulator connects to Core Audio when it boots;
//! when `coreaudiod` restarts (installing or removing any audio driver does it) every simulator
//! booted before keeps a dead connection: no input, no output, and a route that falls back to the
//! Mac's microphone. Only restarting the simulator brings sound back; choosing its input again
//! does not.

use std::collections::{HashMap, HashSet};
use std::time::SystemTime;

use super::host_processes::HostProcesses;

pub struct IosSimulatorSound;

impl IosSimulatorSound {
    /// True when the simulator booted before Core Audio last started. False when either is
    /// unknown.
    pub fn lost_sound(udid: &str) -> bool {
        Self::simulators_without_sound(&HashSet::from([udid.to_owned()])).contains(udid)
    }

    /// Checks all the open simulators against the same Core Audio start time in one process scan.
    pub fn simulators_without_sound(udids: &HashSet<String>) -> HashSet<String> {
        if udids.is_empty() {
            return HashSet::new();
        }
        let mut core_audio = None;
        let mut boots: HashMap<&str, SystemTime> = HashMap::new();
        for pid in HostProcesses::all() {
            match HostProcesses::name(pid).as_deref() {
                Some("coreaudiod") => core_audio = HostProcesses::start_time(pid),
                Some("launchd_sim") => {
                    let arguments = HostProcesses::arguments(pid);
                    if let Some(udid) = udids.iter().find(|udid| arguments.contains(&format!("/{udid}/data/")))
                        && let Some(boot) = HostProcesses::start_time(pid)
                    {
                        boots.insert(udid, boot);
                    }
                }
                _ => continue,
            }
            if core_audio.is_some() && boots.len() == udids.len() {
                break;
            }
        }
        let Some(core_audio) = core_audio else { return HashSet::new() };
        boots
            .into_iter()
            .filter(|(_, boot)| Self::booted_before(*boot, core_audio))
            .map(|(udid, _)| udid.to_owned())
            .collect()
    }

    pub(crate) fn booted_before(simulator_boot: SystemTime, core_audio_start: SystemTime) -> bool {
        simulator_boot < core_audio_start
    }
}

#[cfg(test)]
mod tests {
    use std::time::{Duration, UNIX_EPOCH};

    use super::*;

    #[test]
    fn a_simulator_booted_before_core_audio_started_lost_its_sound() {
        let core_audio = UNIX_EPOCH + Duration::from_secs(1_000);
        assert!(IosSimulatorSound::booted_before(core_audio - Duration::from_secs(1), core_audio));
        assert!(!IosSimulatorSound::booted_before(core_audio + Duration::from_secs(1), core_audio));
    }
}
