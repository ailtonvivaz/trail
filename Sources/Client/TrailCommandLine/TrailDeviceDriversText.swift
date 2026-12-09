import Foundation
import TrailClient

/// `in use by "Claude Code" (cli), "Trail · lane" (desktop, idle)` or `in use by nobody`: one line,
/// the same for `trail observe deviceDrivers` and the device commands.
func deviceDriversText(_ drivers: [DeviceDriver]) -> String {
    guard !drivers.isEmpty else { return "in use by nobody" }
    let entries = drivers.map { driver in
        let client = driver.client
        let label = client.name.map { "\"\(terminalSafeLogText($0))\"" } ?? client.instanceID
        let detail = driver.active ? client.kind.rawValue : "\(client.kind.rawValue), idle"
        return "\(label) (\(detail))"
    }
    return "in use by " + entries.joined(separator: ", ")
}
