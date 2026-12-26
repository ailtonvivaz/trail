//! `CMTime` as safe values.

use objc2_core_media::{
    CMTime, CMTimeFlags, CMTimeRange, CMTimeRoundingMethod, kCMTimeInvalid, kCMTimePositiveInfinity, kCMTimeZero,
};

pub(crate) fn time(value: i64, timescale: i32) -> CMTime {
    // SAFETY: a plain value constructor.
    unsafe { CMTime::new(value, timescale) }
}

pub(crate) fn nanoseconds(value: u64) -> CMTime {
    time(i64::try_from(value).unwrap_or(i64::MAX), 1_000_000_000)
}

pub(crate) fn milliseconds(value: i64) -> CMTime {
    time(value, 1_000)
}

pub(crate) fn zero() -> CMTime {
    // SAFETY: a constant the framework exports for the life of the process.
    unsafe { kCMTimeZero }
}

pub(crate) fn invalid() -> CMTime {
    // SAFETY: as above.
    unsafe { kCMTimeInvalid }
}

pub(crate) fn positive_infinity() -> CMTime {
    // SAFETY: as above.
    unsafe { kCMTimePositiveInfinity }
}

pub(crate) fn is_valid(value: CMTime) -> bool {
    let flags = value.flags;
    flags.contains(CMTimeFlags::Valid)
}

fn is_numeric(value: CMTime) -> bool {
    let flags = value.flags;
    flags.contains(CMTimeFlags::Valid)
        && !flags.intersects(CMTimeFlags::PositiveInfinity | CMTimeFlags::NegativeInfinity | CMTimeFlags::Indefinite)
}

pub(crate) fn seconds(value: CMTime) -> f64 {
    // SAFETY: a plain value.
    unsafe { value.seconds() }
}

pub(crate) fn add(left: CMTime, right: CMTime) -> CMTime {
    // SAFETY: plain values.
    unsafe { left.add(right) }
}

pub(crate) fn subtract(left: CMTime, right: CMTime) -> CMTime {
    // SAFETY: plain values.
    unsafe { left.subtract(right) }
}

pub(crate) fn minimum(left: CMTime, right: CMTime) -> CMTime {
    // SAFETY: plain values.
    unsafe { left.minimum(right) }
}

pub(crate) fn is_before(left: CMTime, right: CMTime) -> bool {
    // SAFETY: plain values.
    unsafe { left.compare(right) < 0 }
}

pub(crate) fn range(start: CMTime, duration: CMTime) -> CMTimeRange {
    // SAFETY: a plain value constructor.
    unsafe { CMTimeRange::new(start, duration) }
}

pub(crate) fn end(range: CMTimeRange) -> CMTime {
    add(range.start, range.duration)
}

/// The time in nanoseconds, rounded half away from zero; `None` for a time that is no number.
pub(crate) fn as_nanoseconds(value: CMTime) -> Option<u64> {
    if !is_numeric(value) {
        return None;
    }
    // SAFETY: a plain numeric value.
    let converted = unsafe { value.convert_scale(1_000_000_000, CMTimeRoundingMethod::RoundHalfAwayFromZero) };
    let nanoseconds = converted.value;
    Some(u64::try_from(nanoseconds).unwrap_or(0))
}
