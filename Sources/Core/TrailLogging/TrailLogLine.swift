import Foundation

/// The text of one line in a Trail log file:
///
///     2026-11-20T12:00:00.123Z notice  daemon[4242] runtime.session: Session retiring
///
/// UTC with milliseconds, so lines of different processes sort together. A message that spans
/// lines keeps them, each continuation indented by a tab: a line that starts with a timestamp is
/// always the start of an entry.
public enum TrailLogLine {
    public static func format(_ entry: TrailLogEntry, process: String, processID: Int32) -> String {
        var line = timestamp(entry.date)
        line += " "
        line += entry.level.name.padding(toLength: 7, withPad: " ", startingAt: 0)
        line += " \(process)[\(processID)] \(entry.category): "
        if entry.message.contains(where: \.isNewline) {
            line += entry.message
                .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .joined(separator: "\n\t")
        } else {
            line += entry.message
        }
        line += "\n"
        return line
    }

    /// The level of a line this type wrote, or `nil` for a continuation or foreign line.
    public static func level(of line: Substring) -> TrailLogLevel? {
        let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard fields.count >= 2, fields[0].count == 24, fields[0].last == "Z" else { return nil }
        return TrailLogLevel(name: String(fields[1]))
    }

    /// ISO 8601, UTC, milliseconds. Computed by hand: a formatter costs more than the rest of the
    /// line, and this runs for every debug line of every process.
    static func timestamp(_ date: Date) -> String {
        let totalMilliseconds = Int64((date.timeIntervalSince1970 * 1_000).rounded(.down))
        let milliseconds = Int(((totalMilliseconds % 1_000) + 1_000) % 1_000)
        let totalSeconds = (totalMilliseconds - Int64(milliseconds)) / 1_000
        let secondsOfDay = Int(((totalSeconds % 86_400) + 86_400) % 86_400)
        let days = (totalSeconds - Int64(secondsOfDay)) / 86_400

        // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        let day = Int(dayOfYear - (153 * monthIndex + 2) / 5 + 1)
        let month = Int(monthIndex < 10 ? monthIndex + 3 : monthIndex - 9)
        let year = Int(yearOfEra + era * 400 + (month <= 2 ? 1 : 0))

        var text = ""
        text.reserveCapacity(24)
        append(year, width: 4, to: &text)
        text += "-"
        append(month, width: 2, to: &text)
        text += "-"
        append(day, width: 2, to: &text)
        text += "T"
        append(secondsOfDay / 3_600, width: 2, to: &text)
        text += ":"
        append(secondsOfDay / 60 % 60, width: 2, to: &text)
        text += ":"
        append(secondsOfDay % 60, width: 2, to: &text)
        text += "."
        append(milliseconds, width: 3, to: &text)
        text += "Z"
        return text
    }

    private static func append(_ value: Int, width: Int, to text: inout String) {
        let digits = String(value)
        if digits.count < width {
            text += String(repeating: "0", count: width - digits.count)
        }
        text += digits
    }
}
