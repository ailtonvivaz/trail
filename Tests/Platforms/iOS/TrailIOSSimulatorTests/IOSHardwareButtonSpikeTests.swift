import Foundation
import Testing
import TrailIOSDeviceFrame
@testable import TrailIOSSimulator

/// Live test. Runs only against a booted Simulator
/// named by `TRAIL_SPIKE_UDID`; `TRAIL_SPIKE_BUTTON` = `page:usage:holdMs` (default volume up).
@Suite("Hardware button spike", .enabled(if: ProcessInfo.processInfo.environment["TRAIL_SPIKE_UDID"] != nil))
struct IOSHardwareButtonSpikeTests {
    @Test("dtuhidd takes a DeviceKit button usage as separate down and up")
    func pressManifestUsage() async throws {
        let environment = ProcessInfo.processInfo.environment
        let udid = try #require(environment["TRAIL_SPIKE_UDID"])
        let parts = (environment["TRAIL_SPIKE_BUTTON"] ?? "12:233:150")
            .split(separator: ":").compactMap { UInt64($0) }
        try #require(parts.count == 3)
        let transport = IOSSimulatorDTUHIDTransport(udid: udid)
        let button = IOSHardwareButtonUsage(page: parts[0], code: parts[1])

        try await transport.sendHardwareButton(button, phase: .down)
        try await Task.sleep(for: .milliseconds(Int(parts[2])))
        try await transport.sendHardwareButton(button, phase: .up)
    }
}
