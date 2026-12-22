//! The simulator's processes as the Mac sees them: its `launchd_sim`, names, parents, start times
//! and arguments.

use std::time::SystemTime;

use trail_ios_toolchain::LOG;
use trail_ios_toolchain::native::all_process_ids;
use trail_logging::LogValue;

use crate::native::{flattened_arguments, kernel_process, parent_process_id};

pub(crate) struct HostProcesses;

impl HostProcesses {
    pub(crate) fn all() -> Vec<i32> {
        all_process_ids().unwrap_or_else(|error| {
            LOG.debug("Host processes could not be listed", &[("cause", LogValue::error(&error))]);
            Vec::new()
        })
    }

    pub(crate) fn name(pid: i32) -> Option<String> {
        kernel_process(pid)?.name
    }

    pub(crate) fn start_time(pid: i32) -> Option<SystemTime> {
        kernel_process(pid)?.started
    }

    pub(crate) fn parent(pid: i32) -> Option<i32> {
        parent_process_id(pid)
    }

    pub(crate) fn arguments(pid: i32) -> String {
        flattened_arguments(pid)
    }

    /// The `launchd_sim` whose arguments carry the UDID: the booted simulator's root process.
    pub(crate) fn launchd_sim(udid: &str) -> Option<i32> {
        Self::all().into_iter().find(|pid| Self::is_launchd_sim(*pid, udid))
    }

    pub(crate) fn is_launchd_sim(pid: i32, udid: &str) -> bool {
        Self::name(pid).as_deref() == Some("launchd_sim") && Self::arguments(pid).contains(udid)
    }
}

#[cfg(test)]
mod tests {
    use std::time::SystemTime;

    use super::*;
    use crate::audio::IosSimulatorSound;

    #[test]
    fn a_simulator_that_is_not_running_has_not_lost_sound() {
        assert!(!IosSimulatorSound::lost_sound(&uuid::Uuid::new_v4().to_string()));
    }

    #[test]
    fn the_process_table_gives_this_process_name_start_time_and_arguments() {
        let pid = i32::try_from(std::process::id()).expect("a process id");
        let start = HostProcesses::start_time(pid).expect("this process started");
        assert!(start <= SystemTime::now());
        assert!(HostProcesses::name(pid).is_some());
        assert!(HostProcesses::all().contains(&pid));
        assert!(!HostProcesses::arguments(pid).is_empty());
        assert_eq!(HostProcesses::launchd_sim(&uuid::Uuid::new_v4().to_string()), None);
    }
}
