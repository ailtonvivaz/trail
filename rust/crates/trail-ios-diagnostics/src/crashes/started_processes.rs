//! The processes `launchd_sim` starts, told apart without reading the same one twice.

use std::collections::{HashMap, HashSet};

use trail_ios_toolchain::native::{child_process_ids, process_arguments};
use trail_ios_toolchain::{DarwinProcessIdentityProvider, HostProcessIdentity, HostProcessIdentityProviding as _};
use trail_logging::LogValue;

use super::LOG;

/// What a guest process runs for its first milliseconds, until it becomes the job it was started
/// for.
const LAUNCHERS: [&str; 2] = ["launchd_sim", "xpcproxy_sim"];
/// How many calls in a row wait for the same process to become its job. One that never does (it is
/// stuck, or cannot be read) is still looked at, whenever something else brings a call.
const AWAITED_CALLS: u32 = 20;

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct StartedProcess {
    pub(crate) pid: i32,
    pub(crate) executable_path: String,
}

/// Every app of a Simulator is a child of its `launchd_sim`, which has up to 300 of them: reading
/// what each one runs at every start is what this spares.
#[derive(Debug, Default)]
pub(crate) struct StartedProcesses {
    read: HashSet<HostProcessIdentity>,
    /// The processes the last call left to the next one, with how many calls left them.
    launching: HashMap<HostProcessIdentity, u32>,
}

impl StartedProcesses {
    /// The children of `root` started since the last call, with the executable each runs.
    pub(crate) fn take(&mut self, root: i32) -> Vec<StartedProcess> {
        match child_process_ids(root) {
            Ok(children) => {
                let running = children.into_iter().filter_map(|pid| DarwinProcessIdentityProvider.identity(pid));
                self.take_from(running, |pid| process_arguments(pid)?.into_iter().next())
            }
            Err(error) => {
                LOG.debug("Could not list the Simulator's processes", &[("cause", LogValue::error(&error))]);
                Vec::new()
            }
        }
    }

    /// Whether another call is worth making even if nothing else starts: on a busy Mac a process
    /// can take longer to become its job than the caller waited.
    pub(crate) fn awaits_launch(&self) -> bool {
        self.launching.values().any(|calls| *calls < AWAITED_CALLS)
    }

    /// One that is still a launcher, or cannot be read yet, is left for the next call.
    pub(crate) fn take_from(
        &mut self,
        running: impl Iterator<Item = HostProcessIdentity>,
        executable: impl Fn(i32) -> Option<String>,
    ) -> Vec<StartedProcess> {
        let mut started = Vec::new();
        let read = std::mem::take(&mut self.read);
        let launching = std::mem::take(&mut self.launching);
        for process in running {
            if read.contains(&process) {
                self.read.insert(process);
            } else if let Some(executable_path) = executable(process.pid).filter(|path| !is_launcher(path)) {
                started.push(StartedProcess { pid: process.pid, executable_path });
                self.read.insert(process);
            } else {
                let calls = launching.get(&process).map_or(1, |calls| calls.saturating_add(1));
                self.launching.insert(process, calls);
            }
        }
        started
    }
}

fn is_launcher(executable_path: &str) -> bool {
    executable_path.rsplit('/').next().is_some_and(|name| LAUNCHERS.contains(&name))
}
