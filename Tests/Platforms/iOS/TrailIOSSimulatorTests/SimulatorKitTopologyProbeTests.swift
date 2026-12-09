import Foundation
import Synchronization
import Testing
@testable import TrailIOSSimulator

/// Live evidence for how SimulatorKit emits surfaces/properties callbacks. It only registers
/// framebuffer callbacks (no Runner, no input), so it is safe beside a daemon on the same device.
@Suite("Real iOS Simulator framebuffer topology probe", .serialized)
struct SimulatorKitTopologyProbeTests {
    @Test(
        "Topology callbacks are attributed to idle, descriptor refresh and re-registration",
        .enabled(if: ProcessInfo.processInfo.environment["TRAIL_REAL_IOS_TOPOLOGY_PROBE_UDID"] != nil)
    )
    func topologyCallbackAttribution() async throws {
        let udid = try #require(
            ProcessInfo.processInfo.environment["TRAIL_REAL_IOS_TOPOLOGY_PROBE_UDID"]
        )
        let counters = Mutex((frames: 0, topology: 0))
        let queue = DispatchQueue(label: "trail.topology-probe")
        let connection = try SimulatorKitFramebufferBackend().connect(
            deviceUDID: udid,
            callbackQueue: queue
        )
        defer { connection.close() }

        func register(
            _ descriptors: [IOSSimulatorFramebufferDescriptor]
        ) throws -> [IOSSimulatorFramebufferRegistration] {
            try descriptors.map {
                try connection.register(
                    descriptor: $0,
                    frameChanged: { counters.withLock { $0.frames += 1 } },
                    topologyChanged: { counters.withLock { $0.topology += 1 } }
                )
            }
        }
        func window(_ label: String) async throws {
            let before = counters.withLock { $0 }
            try await Task.sleep(for: .milliseconds(1_500))
            let after = counters.withLock { $0 }
            print(
                "TRAIL_TOPOLOGY_PROBE window=\(label) "
                    + "topology=\(after.topology - before.topology) "
                    + "frames=\(after.frames - before.frames)"
            )
        }

        let first = try connection.descriptors()
        var registrations = try register(first)
        try await window("after_register")
        try await window("idle")

        let refreshStarted = ContinuousClock.now
        let second = try connection.descriptors()
        print(
            "TRAIL_TOPOLOGY_PROBE descriptorRefreshMs=\(refreshStarted.duration(to: .now)) "
                + "stableIdentity=\(first == second) count=\(second.count)"
        )
        try await window("after_descriptor_refresh")

        for registration in registrations { connection.unregister(registration) }
        registrations = try register(second)
        try await window("after_reregister")
        for registration in registrations { connection.unregister(registration) }
    }
}
