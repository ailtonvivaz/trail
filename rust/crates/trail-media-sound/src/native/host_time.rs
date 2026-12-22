//! The host's uptime clock.

unsafe extern "C" {
    fn clock_gettime_nsec_np(clock_id: libc::clockid_t) -> u64;
}

pub(crate) fn uptime_nanoseconds() -> u64 {
    // SAFETY: takes a clock id by value and has no other requirement.
    unsafe { clock_gettime_nsec_np(libc::CLOCK_UPTIME_RAW) }
}

#[allow(deprecated)]
pub(crate) fn mach_nanoseconds(mach_ticks: u64) -> u64 {
    let mut info = libc::mach_timebase_info { numer: 0, denom: 0 };
    // SAFETY: the out pointer is a live local of the declared type.
    unsafe { libc::mach_timebase_info(&mut info) };
    if info.denom == 0 {
        return mach_ticks;
    }
    let nanoseconds = u128::from(mach_ticks) * u128::from(info.numer) / u128::from(info.denom);
    u64::try_from(nanoseconds).unwrap_or(u64::MAX)
}
