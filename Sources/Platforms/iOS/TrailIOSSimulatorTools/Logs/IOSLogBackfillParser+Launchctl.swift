import TrailIOSShared

extension IOSLogBackfillParser {
    /// Finds an application's host PID in the output of `launchctl list`.
    ///
    /// Matching uses an exact prefix rather than interpolating the bundle ID into a
    /// regex. This has the same safety property as escaping a regex and cannot let a
    /// bundle identifier alter the matching grammar.
    static func applicationProcessID(
        in launchctlOutput: String,
        applicationID: String
    ) -> Int? {
        let labelPrefix = "UIKitApplication:\(applicationID)["
        for line in launchctlOutput.split(separator: "\n", omittingEmptySubsequences: false) {
            let columns = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard columns.count == 3,
                  columns[2].hasPrefix(labelPrefix),
                  let processID = Int(columns[0]),
                  processID > 0
            else {
                continue
            }
            return processID
        }
        return nil
    }
}
