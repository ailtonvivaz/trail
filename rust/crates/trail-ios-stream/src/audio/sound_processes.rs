//! Which of the Mac's processes belong to one booted simulator, and whether one of them is playing.
//! Reading it needs no permission and records nothing.

use super::host_processes::HostProcesses;
use crate::native::{audio_process_is_running_output, audio_process_objects, audio_process_pid};

/// VoiceOver and `systemsoundserver-simd` keep their output running while they are quiet. The kernel
/// cuts a name at 16 characters.
const ALWAYS_RUNNING: [&str; 2] = ["vot", "systemsoundserve"];
/// The processes that play are children of `launchd_sim`; an app extension's helper may be deeper.
const MAXIMUM_DEPTH: usize = 8;

#[derive(Debug, Clone, Copy)]
pub struct IosSimulatorSoundProcesses {
    root: i32,
}

impl IosSimulatorSoundProcesses {
    /// `None` when the simulator is not booted.
    pub fn of(udid: &str) -> Option<Self> {
        HostProcesses::launchd_sim(udid).map(|root| Self { root })
    }

    /// The same simulator boot is still running.
    pub fn is_running(&self, udid: &str) -> bool {
        HostProcesses::is_launchd_sim(self.root, udid)
    }

    pub fn contains(&self, pid: i32) -> bool {
        let mut current = pid;
        for _ in 0..MAXIMUM_DEPTH {
            if current == self.root {
                return true;
            }
            match HostProcesses::parent(current).filter(|_| current > 1) {
                Some(parent) => current = parent,
                None => return false,
            }
        }
        false
    }

    /// Whether an app or service of the simulator has its output running. It can be running and
    /// quiet.
    pub fn is_playing(&self) -> bool {
        audio_process_objects().into_iter().any(|process| {
            audio_process_is_running_output(process)
                && audio_process_pid(process).is_some_and(|pid| {
                    self.contains(pid)
                        && !HostProcesses::name(pid).is_some_and(|name| ALWAYS_RUNNING.contains(&name.as_str()))
                })
        })
    }
}
