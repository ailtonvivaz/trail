use std::collections::{BTreeMap, HashMap};

/// What one process plays into Trail's silent output.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct SilentOutputLevel {
    pub(crate) pid: i32,
    /// 0...1, over the last moment.
    pub(crate) peak: f64,
    /// Seconds since its last audible sample.
    pub(crate) heard_ago: f64,
}

impl SilentOutputLevel {
    /// A process can be several clients of the output at once, and every process that lists the
    /// Mac's devices is one that never plays: those are left out.
    pub(crate) fn by_process(clients: &[HashMap<String, f64>]) -> Vec<Self> {
        let mut levels: BTreeMap<i32, Self> = BTreeMap::new();
        for client in clients {
            let (Some(pid), Some(heard)) = (client.get("pid"), client.get("heard")) else { continue };
            let pid = *pid as i32;
            let peak = client.get("peak").copied().unwrap_or(0.0);
            let level = levels.entry(pid).or_insert(Self { pid, peak, heard_ago: *heard });
            level.peak = level.peak.max(peak);
            level.heard_ago = level.heard_ago.min(*heard);
        }
        levels.into_values().collect()
    }
}
