import Foundation
import TrailRuntime

/// What one stdout line of `xcodebuild -downloadPlatform` means for setup.
public enum XcodeDownloadLineEvent: Sendable, Hashable {
    case progress(PlatformSetupProgress)
    /// "Duplicate of …": the runtime is already installed. The caller treats it as success.
    case alreadyInstalled
    /// The download finished; installing follows.
    case finished
}

/// Line-based parser for the stdout of `xcodebuild -downloadPlatform iOS`.
///
/// Format measured with Xcode 27.2 and iOS 27.3 beta 2 `24C5049d`. The tool
/// redraws one line with carriage returns, so split on `\r` and `\n`. Numbers follow the Mac's
/// locale (`70,6%` on a pt-BR Mac, `70.6%` on en):
///
///     Finding content...
///     Downloading iOS 27.3 Simulator (24C5049d) (arm64): Preparing to download...
///     Downloading iOS 27.3 Simulator (24C5049d) (arm64): 70,6% (6,35 GB of 8,99 GB)
///     Downloading iOS 27.3 Simulator (24C5049d) (arm64): Installing...
///     Downloading iOS 27.3 Simulator (24C5049d) (arm64): Done.
///     iOS 27.3 (24C5049d) - 03AD849E-1418-4E11-A481-6B30D5E90CF5
///
/// "Duplicate of" (already installed) is from public reports and still unmeasured. Every pattern
/// lives in `Patterns`. Unknown lines yield `nil`; nothing here can fail.
public struct XcodeDownloadOutputParser: Sendable {
    /// Total from the plan (index `fileSize`), used to turn a bare percentage into bytes when the
    /// line carries no byte counts.
    public var expectedTotalBytes: Int64?

    public init(expectedTotalBytes: Int64? = nil) {
        self.expectedTotalBytes = expectedTotalBytes
    }

    /// The only place the line formats are written down.
    enum Patterns {
        /// `Downloading iOS 27.3 Simulator (24C5049d) (arm64): <status>`
        static let statusPrefix = #"^downloading\b.*?:\s*(.*)$"#
        static let duplicate = "duplicate of"
        static let finding = "finding content"
        static let preparing = "preparing"
        static let installing = "installing"
        static let done = "done"
        /// The last line: `iOS 27.3 (24C5049d) - <runtime image UUID>`.
        static let installed = #"^\S.*\([0-9A-Za-z]+\)\s+-\s+[0-9A-Fa-f-]{36}$"#
        /// `70,6%` or `70.6%`
        static let percent = #"(\d+(?:[.,]\d+)?)\s*%"#
        /// `(6,35 GB of 8,99 GB)`
        static let bytes =
            #"(\d+(?:[.,]\d+)?)\s*([KMGT]?B)\s+of\s+(\d+(?:[.,]\d+)?)\s*([KMGT]?B)"#
    }

    public func parse(_ line: String) -> XcodeDownloadLineEvent? {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let lowered = text.lowercased()

        if lowered.contains(Patterns.duplicate) { return .alreadyInstalled }
        if lowered.hasPrefix(Patterns.finding) {
            return .progress(PlatformSetupProgress(phase: .preparing))
        }
        if Self.matches(Patterns.installed, text) {
            return .finished
        }
        guard let status = Self.firstCapture(Patterns.statusPrefix, in: text) else { return nil }
        let body = status.trimmingCharacters(in: .whitespaces)
        let loweredBody = body.lowercased()
        if body.isEmpty || loweredBody.hasPrefix(Patterns.preparing) {
            return .progress(PlatformSetupProgress(phase: .preparing))
        }
        if loweredBody.hasPrefix(Patterns.installing) {
            return .progress(PlatformSetupProgress(phase: .installing))
        }
        if loweredBody.hasPrefix(Patterns.done) { return .finished }

        if let bytes = Self.parseBytes(body) {
            return .progress(PlatformSetupProgress(
                phase: .downloading,
                bytesDone: bytes.done,
                bytesTotal: bytes.total
            ))
        }
        if let percent = Self.firstCapture(Patterns.percent, in: body).flatMap(Self.number),
           let total = expectedTotalBytes, total > 0 {
            let fraction = min(max(percent / 100, 0), 1)
            return .progress(PlatformSetupProgress(
                phase: .downloading,
                bytesDone: Int64((Double(total) * fraction).rounded()),
                bytesTotal: total
            ))
        }
        return nil
    }

    /// `6,35` or `6.35` (the tool follows the Mac's locale; sizes never carry a group separator).
    static func number(_ text: String) -> Double? {
        Double(text.replacingOccurrences(of: ",", with: "."))
    }

    // MARK: - Helpers

    private static func parseBytes(_ text: String) -> (done: Int64, total: Int64)? {
        guard let groups = captures(Patterns.bytes, in: text), groups.count == 4,
              let done = number(groups[0]), let total = number(groups[2]),
              let doneUnit = multiplier(groups[1]), let totalUnit = multiplier(groups[3])
        else { return nil }
        return (Int64((done * doneUnit).rounded()), Int64((total * totalUnit).rounded()))
    }

    /// Decimal units, as Xcode prints them (8,321,588,736 B is "8.32 GB").
    private static func multiplier(_ unit: String) -> Double? {
        switch unit.uppercased() {
        case "B": 1
        case "KB": 1e3
        case "MB": 1e6
        case "GB": 1e9
        case "TB": 1e12
        default: nil
        }
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        (try? NSRegularExpression(pattern: pattern))?
            .firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        captures(pattern, in: text)?.first
    }

    private static func captures(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        else {
            IOSSimulatorLog.runtime.debug(
                "Xcode download pattern failed to compile: \(pattern, privacy: .private)"
            )
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        var groups: [String] = []
        for index in 1..<match.numberOfRanges {
            guard let groupRange = Range(match.range(at: index), in: text) else { return nil }
            groups.append(String(text[groupRange]))
        }
        return groups
    }
}

/// Maps how `xcodebuild -downloadPlatform` ended to one of Trail's failure classes. The raw code
/// and text are for the debug log only; the user sees the class.
public enum XcodeDownloadFailureClassifier {
    public static func classify(
        exitCode: Int32?,
        stderrTail: String,
        toolMissing: Bool = false
    ) -> PlatformSetupFailureClass {
        let text = stderrTail.lowercased()

        if toolMissing || exitCode == 127
            || text.contains("unable to find utility")
            || text.contains("xcodebuild: command not found")
        {
            return .tool
        }
        if text.contains("enospc") || text.contains("not enough space")
            || text.contains("no space left") || text.contains("not enough free")
        {
            return .disk
        }
        if text.contains("-1001") || text.contains("timed out") { return .timeout }
        if isServerError(text) { return .server }
        if text.contains("-1009") || text.contains("-1005")
            || text.contains("not connected to the internet")
            || text.contains("connection was lost")
            || text.contains("network connection")
            || text.contains("internet connection appears to be offline")
        {
            return .network
        }
        return .unknown
    }

    private static func isServerError(_ text: String) -> Bool {
        if text.contains("dvtdownloadableerrordomain"),
           matches(#"code[=: ]+(41|49)\b"#, in: text)
        {
            return true
        }
        return matches(#"\b(?:http|status)[ :=]*5\d\d\b"#, in: text)
            || matches(#"\b5\d\d (?:internal server error|bad gateway|service unavailable|gateway time-?out)"#, in: text)
    }

    private static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }
}
