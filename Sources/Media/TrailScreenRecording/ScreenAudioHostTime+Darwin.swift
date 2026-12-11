#if canImport(Darwin)
import Darwin

/// The host's uptime clock in nanoseconds (`mach_absolute_time` converted, not counting sleep), the clock
/// device audio sources stamp their blocks with. `CLOCK_UPTIME_RAW` is `mach_absolute_time` already in
/// nanoseconds, so a source that holds Mach ticks (a CoreMedia host time, an `AudioTimeStamp`) converts with
/// `nanoseconds(machTicks:)`.
package enum ScreenAudioHostTime {
    package static func now() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    package static func nanoseconds(machTicks: UInt64) -> UInt64 {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom != 0 else { return machTicks }
        let (product, overflow) = machTicks.multipliedReportingOverflow(by: UInt64(info.numer))
        if overflow {
            // Past ~584 years of ticks at 1:1; keep the precision loss rather than trap.
            return UInt64(Double(machTicks) * Double(info.numer) / Double(info.denom))
        }
        return product / UInt64(info.denom)
    }
}
#endif
