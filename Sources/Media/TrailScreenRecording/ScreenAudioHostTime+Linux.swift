#if !canImport(Darwin)
import Foundation

/// The host's uptime clock in nanoseconds, not counting suspend: `CLOCK_MONOTONIC` on Linux, the clock the
/// Mac's `CLOCK_UPTIME_RAW` matches. Device audio sources stamp their blocks with it.
package enum ScreenAudioHostTime {
    package static func now() -> UInt64 {
        var time = timespec()
        clock_gettime(CLOCK_MONOTONIC, &time)
        return UInt64(time.tv_sec) &* 1_000_000_000 &+ UInt64(time.tv_nsec)
    }
}
#endif
