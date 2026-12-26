//! When a device's sound happened, on the host's clock.

/// Places device-clock stamps on the host clock: the first block is anchored once, later ones by
/// their stamp's distance from it, so socket jitter is never read as a gap or an overlap.
#[derive(Debug, Clone, Copy, Default)]
pub struct ScreenAudioDeviceClockAnchor {
    /// Host and device time of the first block's first sample.
    anchor: Option<(u64, u64)>,
    last_host: u64,
}

impl ScreenAudioDeviceClockAnchor {
    pub fn host_nanoseconds(
        &mut self,
        device_microseconds: u64,
        arrived_host_nanoseconds: u64,
        block_nanoseconds: u64,
    ) -> u64 {
        // Arrival is the end of the first block's samples: its first sample is one duration earlier.
        let (origin_host, origin_device) = *self
            .anchor
            .get_or_insert((arrived_host_nanoseconds.saturating_sub(block_nanoseconds), device_microseconds));
        let elapsed = device_microseconds.saturating_sub(origin_device).wrapping_mul(1_000);
        let host = origin_host.wrapping_add(elapsed).max(self.last_host);
        self.last_host = host;
        host
    }
}
