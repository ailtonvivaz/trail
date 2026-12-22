use std::time::Duration;

/// How long the host operations of the tools may take and how much of their output they keep.
///
/// These are limits of host processes and memory, not input a person sees. A caller may tune them
/// for a controlled fixture, but the raw log tail stays capped, so a verbose Simulator cannot grow
/// an unbounded backfill in memory.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosSimulatorToolsPolicy {
    /// Deadline for `launchctl list` when resolving an application-scoped log target.
    pub launchctl_timeout: Duration,
    /// Deadline for one finite `log show` backfill.
    pub log_backfill_timeout: Duration,
    /// Longest stderr prefix kept, privately, for diagnostics of host commands.
    pub standard_error_limit_bytes: usize,
    /// Longest raw unified-log line accepted.
    pub max_log_line_bytes: usize,
    /// Newest raw log lines kept before parsing. Raised to the request's entry limit, never above
    /// [`Self::MAXIMUM_RAW_LOG_TAIL_CAPACITY`].
    pub raw_log_tail_capacity: usize,
    /// Deadline for resolving one application's data container.
    pub app_data_container_timeout: Duration,
    /// Deadline for one finite environment change, such as setting the location.
    pub environment_mutation_timeout: Duration,
    /// Deadline for one finite hook configuration or probe command.
    pub hooks_command_timeout: Duration,
}

impl IosSimulatorToolsPolicy {
    pub const MAXIMUM_RAW_LOG_TAIL_CAPACITY: usize = 10_000;
}

impl Default for IosSimulatorToolsPolicy {
    fn default() -> Self {
        Self {
            launchctl_timeout: Duration::from_secs(5),
            log_backfill_timeout: Duration::from_secs(10),
            standard_error_limit_bytes: 64 * 1_024,
            max_log_line_bytes: 256 * 1_024,
            raw_log_tail_capacity: 1_000,
            app_data_container_timeout: Duration::from_secs(5),
            environment_mutation_timeout: Duration::from_secs(10),
            hooks_command_timeout: Duration::from_secs(8),
        }
    }
}
