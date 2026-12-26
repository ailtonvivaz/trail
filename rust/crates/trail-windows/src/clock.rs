//! The clock every process of this computer reads the same.
#![allow(unsafe_code)]

use windows_sys::Win32::System::Performance::{QueryPerformanceCounter, QueryPerformanceFrequency};

/// Nanoseconds of the performance counter, which only goes forward.
pub fn uptime_nanoseconds() -> u64 {
    let (mut count, mut frequency) = (0, 0);
    // SAFETY: both pointers are live locals; neither call fails on a supported Windows.
    unsafe {
        QueryPerformanceCounter(&mut count);
        QueryPerformanceFrequency(&mut frequency);
    }
    let nanoseconds = i128::from(count) * 1_000_000_000 / i128::from(frequency).max(1);
    u64::try_from(nanoseconds).unwrap_or(0)
}
