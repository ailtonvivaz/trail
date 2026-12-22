//! The guest's clock, as `logcat` takes a cutoff.

pub struct AndroidLogcatTime;

impl AndroidLogcatTime {
    /// Converts Android toybox `date +%s.%3N` output into logcat's documented epoch cutoff.
    /// Reading the guest clock avoids assuming that the host and Emulator clocks agree.
    pub fn cutoff_epoch(guest_date_output: &str, lookback_seconds: i64) -> Option<String> {
        if lookback_seconds <= 0 {
            return None;
        }
        let (seconds, milliseconds) = guest_date_output.trim().split_once('.')?;
        let digits = |text: &str| !text.is_empty() && text.bytes().all(|byte| byte.is_ascii_digit());
        if !digits(seconds) || milliseconds.len() != 3 || !digits(milliseconds) {
            return None;
        }
        let current = seconds.parse::<u64>().ok()?.checked_mul(1_000)?.checked_add(milliseconds.parse().ok()?)?;
        let lookback = u64::try_from(lookback_seconds).ok()?.checked_mul(1_000)?;
        let cutoff = current.checked_sub(lookback)?;
        Some(format!("{}.{:03}", cutoff / 1_000, cutoff % 1_000))
    }
}
