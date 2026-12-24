//! The deadlines, graces and intervals every Session follows.

/// Every field has a default (`RuntimePolicy::default()`); a caller changes only what it needs:
/// `RuntimePolicy { idle_retention_nanoseconds: 1, ..RuntimePolicy::default() }`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct RuntimePolicy {
    pub discovery_deadline_nanoseconds: u64,
    pub runner_cold_build_deadline_nanoseconds: u64,
    pub artifact_verification_deadline_nanoseconds: u64,
    /// `xcodebuild -version` and `xcrun --show-sdk-*` before a Runner build. Cold, on a slow Mac
    /// (measured in a macOS 26 VM), the first `xcodebuild -version` alone takes more than ten
    /// seconds, so the verification deadline refused every build before it started.
    pub toolchain_probe_deadline_nanoseconds: u64,
    pub installation_deadline_nanoseconds: u64,
    pub runner_start_deadline_nanoseconds: u64,
    pub connection_deadline_nanoseconds: u64,
    pub handshake_deadline_nanoseconds: u64,
    pub ping_deadline_nanoseconds: u64,
    pub cancellation_grace_nanoseconds: u64,
    pub resource_cleanup_deadline_nanoseconds: u64,
    pub retirement_deadline_nanoseconds: u64,
    /// How long a physical device stays with Trail after the last command that used it. Opening it
    /// again takes seconds, so the pauses of someone at work with it must fit in here.
    pub idle_retention_nanoseconds: u64,
    pub shutdown_owner_drain_nanoseconds: u64,
    pub shutdown_slot_teardown_nanoseconds: u64,
    pub application_context_heartbeat_nanoseconds: u64,
    pub application_context_degraded_poll_nanoseconds: u64,
    /// Ceiling of the degraded re-read delay, which doubles from
    /// `application_context_degraded_poll_nanoseconds`.
    pub application_context_degraded_ceiling_nanoseconds: u64,
    /// Safety-net period of the power watch: it reads each device with a Session on every device
    /// catalog change signal, and at this interval for a change no signal reported.
    pub device_power_watch_interval_nanoseconds: u64,
    /// How long a requested device waits between reconnection attempts when no availability
    /// signal arrives first (`DeviceUsageKeeper`).
    pub usage_reconnect_interval_nanoseconds: u64,
    /// Ceiling of the reconnection delay, which doubles from `usage_reconnect_interval_nanoseconds`.
    pub usage_reconnect_ceiling_nanoseconds: u64,
    /// How long a Session must stay open to count as stable and reset the reconnection backoff.
    pub usage_stable_session_nanoseconds: u64,
    /// How long a present device may fail to hold a stable Session before the request gives up
    /// (`failed`); time the device is away does not count.
    pub usage_give_up_nanoseconds: u64,
}

impl RuntimePolicy {
    pub const DEFAULT: RuntimePolicy = RuntimePolicy {
        discovery_deadline_nanoseconds: 10_000_000_000,
        runner_cold_build_deadline_nanoseconds: 900_000_000_000,
        artifact_verification_deadline_nanoseconds: 10_000_000_000,
        toolchain_probe_deadline_nanoseconds: 60_000_000_000,
        installation_deadline_nanoseconds: 120_000_000_000,
        runner_start_deadline_nanoseconds: 60_000_000_000,
        connection_deadline_nanoseconds: 15_000_000_000,
        handshake_deadline_nanoseconds: 10_000_000_000,
        ping_deadline_nanoseconds: 5_000_000_000,
        cancellation_grace_nanoseconds: 2_000_000_000,
        resource_cleanup_deadline_nanoseconds: 10_000_000_000,
        retirement_deadline_nanoseconds: 60_000_000_000,
        idle_retention_nanoseconds: 300_000_000_000,
        shutdown_owner_drain_nanoseconds: 10_000_000_000,
        shutdown_slot_teardown_nanoseconds: 60_000_000_000,
        application_context_heartbeat_nanoseconds: 10_000_000_000,
        application_context_degraded_poll_nanoseconds: 2_000_000_000,
        application_context_degraded_ceiling_nanoseconds: 30_000_000_000,
        device_power_watch_interval_nanoseconds: 5_000_000_000,
        usage_reconnect_interval_nanoseconds: 5_000_000_000,
        usage_reconnect_ceiling_nanoseconds: 60_000_000_000,
        usage_stable_session_nanoseconds: 30_000_000_000,
        usage_give_up_nanoseconds: 600_000_000_000,
    };
}

impl Default for RuntimePolicy {
    fn default() -> Self {
        Self::DEFAULT
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_policy_changes_only_the_fields_it_names() {
        let policy = RuntimePolicy { idle_retention_nanoseconds: 1, ..RuntimePolicy::default() };
        assert_eq!(policy.idle_retention_nanoseconds, 1);
        assert_eq!(policy.retirement_deadline_nanoseconds, 60_000_000_000);
        assert_eq!(RuntimePolicy::default(), RuntimePolicy::DEFAULT);
    }
}
