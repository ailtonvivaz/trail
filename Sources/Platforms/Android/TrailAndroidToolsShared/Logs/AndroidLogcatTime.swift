import Foundation

enum AndroidLogcatTime {
    /// Converts Android toybox `date +%s.%3N` output into logcat's documented epoch cutoff.
    /// Reading the guest clock avoids assuming that the host and Emulator clocks agree.
    static func cutoffEpoch(
        guestDateOutput: String,
        lookbackSeconds: Int,
    ) -> String? {
        guard lookbackSeconds > 0 else { return nil }
        let value = guestDateOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = value.split(
            separator: ".",
            maxSplits: 1,
            omittingEmptySubsequences: false,
        )
        guard components.count == 2,
              isASCIIDigits(components[0]),
              components[1].utf8.count == 3,
              isASCIIDigits(components[1]),
              let seconds = UInt64(components[0]),
              let milliseconds = UInt64(components[1]),
              let lookback = UInt64(exactly: lookbackSeconds)
        else { return nil }

        let (epochMilliseconds, epochOverflow) = seconds.multipliedReportingOverflow(by: 1000)
        guard !epochOverflow else { return nil }
        let (currentMilliseconds, fractionOverflow) = epochMilliseconds
            .addingReportingOverflow(milliseconds)
        let (lookbackMilliseconds, lookbackOverflow) = lookback
            .multipliedReportingOverflow(by: 1000)
        guard !fractionOverflow,
              !lookbackOverflow,
              currentMilliseconds >= lookbackMilliseconds
        else { return nil }

        let cutoff = currentMilliseconds - lookbackMilliseconds
        let fraction = String(cutoff % 1000)
        return "\(cutoff / 1000).\(String(repeating: "0", count: 3 - fraction.count))\(fraction)"
    }

    private static func isASCIIDigits(_ value: Substring) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (0x30 ... 0x39).contains($0) }
    }
}
