use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use trail_ios_toolchain::native::{all_process_ids, process_arguments};
use trail_ios_toolchain::{DarwinLaunchdSimProcessLocator, IosSimulatorLaunchdProcessLocating, LOG};
use trail_logging::LogValue;

use crate::native;

/// One guest process, as the host kernel accounts for it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct LaunchdSimProcessEntry {
    pub pid: i32,
    pub name: String,
    pub physical_footprint_bytes: u64,
}

/// One guest process and the executable it runs, read from its argv[0].
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct LaunchdSimGuestProcess {
    pub pid: i32,
    pub executable_path: String,
}

/// What one Simulator is costing the host right now, plus how loaded the host is.
#[derive(Debug, Clone, PartialEq)]
pub struct LaunchdSimProcessSample {
    pub udid: String,
    pub process_count: usize,
    pub physical_footprint_bytes: u64,
    /// The heaviest processes, as many as the caller asked for.
    pub heaviest: Vec<LaunchdSimProcessEntry>,
    pub host_load_average_1m: f64,
    pub host_swap_used_bytes: u64,
}

impl LaunchdSimProcessSample {
    pub fn physical_footprint_megabytes(&self) -> u64 {
        self.physical_footprint_bytes / 1_048_576
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HostPressure {
    pub load_average_1m: f64,
    pub swap_used_bytes: u64,
}

/// Counts and weighs the `launchd_sim` tree of one Simulator without `ps` or `top`.
///
/// A Simulator process costs 30 to 100 MB of shared-cache relocation whatever it does, so the
/// number of processes is the figure that moves the host; both come from the same walk. The read is
/// in process (`proc_listallpids`, `KERN_PROCARGS2`, `proc_pid_rusage`): about a quarter of a
/// second for 255 processes, cheap enough to attach to a boot timeout or a boot-identity failure
/// when they most need explaining. Every call blocks.
#[derive(Clone)]
pub struct LaunchdSimProcessSampler {
    process_locator: Arc<dyn IosSimulatorLaunchdProcessLocating>,
}

impl Default for LaunchdSimProcessSampler {
    fn default() -> Self {
        Self::new(Arc::new(DarwinLaunchdSimProcessLocator))
    }
}

impl LaunchdSimProcessSampler {
    pub fn new(process_locator: Arc<dyn IosSimulatorLaunchdProcessLocating>) -> Self {
        Self { process_locator }
    }

    /// `None` when the device has no `launchd_sim`, which is the answer for a device that is not
    /// booted, never a sample of zero processes.
    pub fn sample(&self, udid: &str, top_count: usize) -> Option<LaunchdSimProcessSample> {
        let mut entries: Vec<LaunchdSimProcessEntry> = self
            .tree_pids(udid)?
            .into_iter()
            .map(|pid| LaunchdSimProcessEntry {
                pid,
                name: name(pid),
                physical_footprint_bytes: native::physical_footprint(pid),
            })
            .collect();
        let process_count = entries.len();
        let total = entries.iter().fold(0u64, |total, entry| total.wrapping_add(entry.physical_footprint_bytes));
        entries.sort_by_key(|entry| std::cmp::Reverse(entry.physical_footprint_bytes));
        entries.truncate(top_count);
        let host = Self::host_pressure();
        Some(LaunchdSimProcessSample {
            udid: udid.to_owned(),
            process_count,
            physical_footprint_bytes: total,
            heaviest: entries,
            host_load_average_1m: host.load_average_1m,
            host_swap_used_bytes: host.swap_used_bytes,
        })
    }

    /// Every process of one Simulator with the executable it runs. `None` when it is not booted.
    pub fn guest_processes(&self, udid: &str) -> Option<Vec<LaunchdSimGuestProcess>> {
        Some(
            self.tree_pids(udid)?
                .into_iter()
                .filter_map(|pid| {
                    let executable_path = process_arguments(pid)?.into_iter().next()?;
                    Some(LaunchdSimGuestProcess { pid, executable_path })
                })
                .collect(),
        )
    }

    /// The host pid of the Simulator's `launchd_sim`, the parent of every guest process; `None`
    /// when the device is not booted. Crash capture watches it for forks (new app processes).
    pub fn root_process_id(&self, udid: &str) -> Option<i32> {
        match self.process_locator.launchd_sim_pids(udid) {
            // Two launchd_sim for one UDID cannot happen; if it ever did, the tree would be
            // ambiguous and a number worse than none.
            Ok(pids) => (pids.len() == 1).then(|| pids[0]),
            Err(error) => {
                LOG.debug(
                    "Could not locate launchd_sim while sampling",
                    &[("udid", LogValue::id(udid)), ("cause", LogValue::error(&error))],
                );
                None
            }
        }
    }

    /// Load and swap of the host itself: a slim Simulator's point is the host staying usable.
    pub fn host_pressure() -> HostPressure {
        HostPressure { load_average_1m: native::load_average_1m(), swap_used_bytes: native::swap_used_bytes() }
    }

    /// `launchd_sim` and everything under it, from one read of the host process table.
    fn tree_pids(&self, udid: &str) -> Option<Vec<i32>> {
        let root = self.root_process_id(udid)?;
        let pids = match all_process_ids() {
            Ok(pids) => pids,
            Err(error) => {
                LOG.debug(
                    "Could not read the host process table while walking a Simulator",
                    &[("udid", LogValue::id(udid)), ("cause", LogValue::error(&error))],
                );
                return None;
            }
        };

        let mut children: HashMap<i32, Vec<i32>> = HashMap::new();
        for pid in pids {
            if let Some(parent) = native::parent_pid(pid) {
                children.entry(parent).or_default().push(pid);
            }
        }

        let mut tree = Vec::new();
        let mut stack = vec![root];
        let mut seen = HashSet::new();
        while let Some(pid) = stack.pop() {
            if !seen.insert(pid) {
                continue;
            }
            tree.push(pid);
            stack.extend(children.get(&pid).into_iter().flatten());
        }
        Some(tree)
    }
}

/// `proc_name` fails for guest processes, so the name comes from argv[0] as it does for
/// `launchd_sim` itself; `proc_name` is the fallback.
fn name(pid: i32) -> String {
    process_arguments(pid)
        .and_then(|arguments| {
            arguments.first()?.split('/').rfind(|part| !part.is_empty()).map(str::to_owned)
        })
        .or_else(|| native::process_name(pid))
        .unwrap_or_else(|| "?".to_owned())
}
