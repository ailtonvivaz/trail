//! The limits of the physical device's tool providers.

use std::time::Duration;

use trail_diagnostics::LogBackfillRequest;

/// How long the host operations of the tools may take and how much they keep. Limits of host
/// processes and memory, not input a person sees.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosDeviceToolsPolicy {
    /// Most bytes of the device's log archive one backfill asks for (the library holds it in
    /// memory).
    pub log_archive_size_limit_bytes: u64,
    /// Deadline of each host command of a backfill (`tar`, `log show`).
    pub host_command_timeout: Duration,
    /// Longest stderr prefix kept, privately, for diagnostics.
    pub standard_error_limit_bytes: usize,
    /// Longest raw `log show` line accepted, in UTF-8 bytes.
    pub max_log_line_bytes: usize,
    /// Newest raw lines kept before parsing; raised to the request's limit, never above
    /// [`Self::MAXIMUM_RAW_LOG_TAIL_CAPACITY`].
    pub raw_log_tail_capacity: usize,
    /// Most lines the in-memory log ring of one Session generation keeps (at least one).
    pub log_ring_maximum_lines: usize,
    /// Most bytes (raw line plus message) the log ring keeps (at least one); the oldest lines go
    /// first.
    pub log_ring_maximum_bytes: usize,
    /// Most bytes of the device's log archive one explicit export asks for (the library holds it in
    /// memory).
    pub log_export_size_limit_bytes: u64,
    /// Deadline of the export's host command (`tar` unpacking an archive of hundreds of MB).
    pub log_export_command_timeout: Duration,
}

impl IosDeviceToolsPolicy {
    pub const MAXIMUM_RAW_LOG_TAIL_CAPACITY: usize = 10_000;

    /// Raw lines to keep for `request`: its limit plus the two control records `log show` may
    /// append, never more than the maximum.
    pub fn raw_tail_capacity(&self, request: &LogBackfillRequest) -> usize {
        let control_slots = 2;
        let limit = usize::try_from(request.limit).unwrap_or(0);
        let minimum = Self::MAXIMUM_RAW_LOG_TAIL_CAPACITY.min(limit.saturating_add(control_slots));
        let configured = self.raw_log_tail_capacity.clamp(1, Self::MAXIMUM_RAW_LOG_TAIL_CAPACITY);
        minimum.max(configured)
    }
}

impl Default for IosDeviceToolsPolicy {
    fn default() -> Self {
        Self {
            log_archive_size_limit_bytes: 64 * 1_024 * 1_024,
            host_command_timeout: Duration::from_secs(60),
            standard_error_limit_bytes: 64 * 1_024,
            max_log_line_bytes: 256 * 1_024,
            raw_log_tail_capacity: 1_000,
            log_ring_maximum_lines: 20_000,
            log_ring_maximum_bytes: 16 * 1_024 * 1_024,
            log_export_size_limit_bytes: 1_024 * 1_024 * 1_024,
            log_export_command_timeout: Duration::from_secs(300),
        }
    }
}
