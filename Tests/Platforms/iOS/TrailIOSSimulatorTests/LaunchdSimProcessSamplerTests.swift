import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct LaunchdSimProcessSamplerTests {
    @Test("A device that is not booted has no sample, never a sample of zero")
    func returnsNothingForAnUnbootedDevice() {
        let sampler = LaunchdSimProcessSampler(processLocator: StubLaunchdLocator(pids: [:]))

        #expect(sampler.sample(udid: "SIM-A") == nil)
    }

    @Test("Two launchd_sim for one device make the tree ambiguous, so there is no number")
    func returnsNothingWhenTheTreeIsAmbiguous() {
        let sampler = LaunchdSimProcessSampler(
            processLocator: StubLaunchdLocator(pids: ["SIM-A": [10, 11]])
        )

        #expect(sampler.sample(udid: "SIM-A") == nil)
    }

    @Test("A process table that cannot be read is no sample, not a wrong one")
    func returnsNothingWhenTheLocatorFails() {
        let sampler = LaunchdSimProcessSampler(processLocator: FailingLaunchdLocator())

        #expect(sampler.sample(udid: "SIM-A") == nil)
    }

    @Test("Host load and swap come from the host, and are plausible")
    func readsHostPressure() {
        let pressure = LaunchdSimProcessSampler.hostPressure()

        #expect(pressure.loadAverage1m >= 0)
        #expect(pressure.loadAverage1m < 10_000)
    }

    @Test("This process is its own tree of one")
    func samplesARealTree() {
        let sampler = LaunchdSimProcessSampler(
            processLocator: StubLaunchdLocator(pids: ["SIM-A": [getpid()]])
        )

        let sample = sampler.sample(udid: "SIM-A", topCount: 3)

        #expect(sample?.processCount ?? 0 >= 1)
        #expect(sample?.physicalFootprintBytes ?? 0 > 0)
        #expect(sample?.heaviest.count ?? 0 >= 1)
        #expect(sample?.udid == "SIM-A")
    }
}

private struct StubLaunchdLocator: IOSSimulatorLaunchdProcessLocating {
    let pids: [String: [Int32]]

    func launchdSimPIDs(forUDID udid: String) throws -> [Int32] { pids[udid] ?? [] }
}

private struct FailingLaunchdLocator: IOSSimulatorLaunchdProcessLocating {
    func launchdSimPIDs(forUDID _: String) throws -> [Int32] {
        throw TrailError(code: .deviceNotReady, message: "The host process table could not be read.")
    }
}
