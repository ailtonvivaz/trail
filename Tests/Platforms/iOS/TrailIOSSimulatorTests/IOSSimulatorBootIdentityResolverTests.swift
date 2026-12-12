import Darwin
import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct IOSSimulatorBootIdentityResolverTests {
    @Test("A booted Simulator uses its host launchd_sim generation as boot identity")
    func resolvesLaunchdSimGeneration() throws {
        let resolver = IOSSimulatorBootIdentityResolver(
            processLocator: StubProcessLocator(pidsByUDID: ["SIM-A": [43_783]]),
            processIdentityProvider: StubProcessIdentityProvider(
                identities: [
                    43_783: HostProcessIdentity(
                        pid: 43_783,
                        startSeconds: 1_785_617_536,
                        startMicroseconds: 302_564
                    )
                ]
            )
        )

        let identity = try resolver.resolveBootIdentity(for: makeDevice(nativeIdentifier: "SIM-A"))

        #expect(
            identity
                == "launchd-sim:19:ios-simulator:SIM-A:43:com.apple.CoreSimulator.SimRuntime.iOS-27-2:23:43783:1785617536:302564"
        )
    }

    @Test("PID reuse cannot preserve the same boot identity")
    func distinguishesReusedPID() throws {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "SIM-A")
        let first = IOSSimulatorBootIdentityResolver.compose(
            deviceID: deviceID,
            runtime: "iOS-27-2",
            processIdentity: HostProcessIdentity(pid: 91, startSeconds: 1_000, startMicroseconds: 10)
        )
        let reused = IOSSimulatorBootIdentityResolver.compose(
            deviceID: deviceID,
            runtime: "iOS-27-2",
            processIdentity: HostProcessIdentity(pid: 91, startSeconds: 1_001, startMicroseconds: 11)
        )

        #expect(first != reused)
    }

    @Test(
        "Missing, ambiguous or vanished launchd_sim fails closed with a retryable typed error",
        arguments: [
            ([Int32](), "launchd_sim_not_found"),
            ([100, 101], "launchd_sim_ambiguous"),
            ([999], "process_not_found"),
        ]
    )
    func failsClosed(pids: [Int32], cause: String) throws {
        let resolver = IOSSimulatorBootIdentityResolver(
            processLocator: StubProcessLocator(pidsByUDID: ["SIM-A": pids]),
            processIdentityProvider: StubProcessIdentityProvider(
                identities: [
                    100: HostProcessIdentity(pid: 100, startSeconds: 1, startMicroseconds: 1),
                    101: HostProcessIdentity(pid: 101, startSeconds: 2, startMicroseconds: 2),
                ]
            )
        )

        let error = try #require(throws: TrailError.self) {
            try resolver.resolveBootIdentity(for: makeDevice(nativeIdentifier: "SIM-A"))
        }
        #expect(error.code == .deviceNotReady)
        #expect(error.retryable)
        #expect(error.details.contains(.init(key: "cause", value: cause)))
    }

    @Test("A reboot during the probe fails closed")
    func rejectsLaunchdSimChange() throws {
        let resolver = IOSSimulatorBootIdentityResolver(
            processLocator: SequencedProcessLocator(results: [[100], [101]]),
            processIdentityProvider: StubProcessIdentityProvider(
                identities: [
                    100: HostProcessIdentity(pid: 100, startSeconds: 1_000, startMicroseconds: 1),
                    101: HostProcessIdentity(pid: 101, startSeconds: 1_010, startMicroseconds: 1),
                ]
            )
        )

        let error = try #require(throws: TrailError.self) {
            try resolver.resolveBootIdentity(for: makeDevice(nativeIdentifier: "SIM-A"))
        }
        #expect(error.code == .deviceNotReady)
        #expect(error.details.contains(.init(key: "cause", value: "launchd_sim_changed")))
    }

    @Test("A stopped Simulator has no boot identity")
    func rejectsStoppedDevice() throws {
        let resolver = IOSSimulatorBootIdentityResolver(
            processLocator: StubProcessLocator(pidsByUDID: [:]),
            processIdentityProvider: StubProcessIdentityProvider(identities: [:])
        )

        let error = try #require(throws: TrailError.self) {
            try resolver.resolveBootIdentity(
                for: makeDevice(nativeIdentifier: "SIM-A", observedState: .stopped)
            )
        }
        #expect(error.code == .deviceNotReady)
    }

    @Test("Only the launchd_sim bootstrapped from the device's own data directory belongs to it")
    func matchesBootstrapPathComponent() {
        let set = "/Users/me/Library/Developer/CoreSimulator/Devices"
        let own = ["launchd_sim", "\(set)/SIM-A/data/var/run/launchd_bootstrap.plist"]
        let prefixed = ["launchd_sim", "\(set)/XSIM-A/data/var/run/launchd_bootstrap.plist"]
        let execOnly = ["/SIM-A/data/launchd_sim"]

        #expect(DarwinLaunchdSimProcessLocator.bootstrapArgumentsBelong(own, toUDID: "SIM-A"))
        #expect(!DarwinLaunchdSimProcessLocator.bootstrapArgumentsBelong(prefixed, toUDID: "SIM-A"))
        #expect(!DarwinLaunchdSimProcessLocator.bootstrapArgumentsBelong(execOnly, toUDID: "SIM-A"))
    }

    @Test("launchd_sim is recognized from argv[0], since proc_name fails for it on the host")
    func recognizesLaunchdSimFromArgv0() {
        #expect(DarwinLaunchdSimProcessLocator.isLaunchdSim(["launchd_sim", "/x/data/plist"]))
        #expect(DarwinLaunchdSimProcessLocator.isLaunchdSim(["/usr/libexec/launchd_sim", "/x"]))
        #expect(!DarwinLaunchdSimProcessLocator.isLaunchdSim(["launchd", "/x/data/plist"]))
        #expect(!DarwinLaunchdSimProcessLocator.isLaunchdSim([]))
    }

    @Test(
        "The booted simulator's launchd_sim is found in the host process table", .tags(.live),
        .enabled(if: ProcessInfo.processInfo.environment["TRAIL_LIVE_SIM_UDID"] != nil)
    )
    func findsLiveLaunchdSim() throws {
        let udid = try #require(ProcessInfo.processInfo.environment["TRAIL_LIVE_SIM_UDID"])
        #expect(try !DarwinLaunchdSimProcessLocator().launchdSimPIDs(forUDID: udid).isEmpty)
    }

    @Test("KERN_PROCARGS2 parsing skips the exec path and its padding")
    func parsesProcessArguments() {
        var buffer = withUnsafeBytes(of: Int32(2)) { Array($0) }
        buffer += Array("/usr/bin/launchd_sim".utf8) + [0, 0, 0]
        buffer += Array("launchd_sim".utf8) + [0]
        buffer += Array("/D/SIM-A/data/x.plist".utf8) + [0]
        buffer += Array("PATH=/usr/bin".utf8) + [0]

        #expect(
            DarwinLaunchdSimProcessLocator.parseProcessArguments(buffer)
                == ["launchd_sim", "/D/SIM-A/data/x.plist"]
        )
        #expect(DarwinLaunchdSimProcessLocator.parseProcessArguments(Array(buffer.prefix(30))) == nil)
    }

    @Test("The live process table yields no launchd_sim for an unknown UDID")
    func liveLocatorReadsProcessTable() throws {
        let pids = try DarwinLaunchdSimProcessLocator().launchdSimPIDs(
            forUDID: "00000000-0000-0000-0000-000000000000"
        )
        #expect(pids.isEmpty)
    }

    private func makeDevice(
        nativeIdentifier: String,
        observedState: DeviceObservedState = .started
    ) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeIdentifier),
            platform: .iOS,
            environment: .simulator,
            name: "iPhone",
            runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
            observedState: observedState,
            observedMonotonicNanoseconds: 1
        )
    }
}

private struct StubProcessLocator: IOSSimulatorLaunchdProcessLocating {
    let pidsByUDID: [String: [Int32]]

    func launchdSimPIDs(forUDID udid: String) throws -> [Int32] {
        pidsByUDID[udid] ?? []
    }
}

private final class SequencedProcessLocator: IOSSimulatorLaunchdProcessLocating, @unchecked Sendable {
    private let lock = NSLock()
    private var results: [[Int32]]

    init(results: [[Int32]]) {
        self.results = results
    }

    func launchdSimPIDs(forUDID _: String) throws -> [Int32] {
        try lock.withLock {
            guard !results.isEmpty else {
                throw TrailError(code: .internal, message: "The test locator queue is empty.")
            }
            return results.removeFirst()
        }
    }
}

private struct StubProcessIdentityProvider: HostProcessIdentityProviding {
    let identities: [Int32: HostProcessIdentity]

    func identity(for pid: Int32) -> HostProcessIdentity? {
        identities[pid]
    }
}
