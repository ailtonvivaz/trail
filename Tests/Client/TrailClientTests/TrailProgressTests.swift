import Foundation
import Synchronization
import Testing

@testable import TrailClient

@Suite("Trail progress")
struct TrailProgressTests {
    private final class Recorder: Sendable {
        private let storage = Mutex<[TrailProgressUpdate]>([])
        var updates: [TrailProgressUpdate] { storage.withLock { $0 } }
        func append(_ update: TrailProgressUpdate) { storage.withLock { $0.append(update) } }
    }

    @Test("without a reporter a stage only runs its operation")
    func noReporter() async throws {
        #expect(TrailProgress.reporter == nil)
        let value = await TrailProgress.stage("Anything") { 42 }
        #expect(value == 42)
    }

    @Test("nested stages report in order, a note renames the current one, and progress only grows")
    func stages() async throws {
        let recorder = Recorder()
        let reporter = TrailProgressReporter(heartbeat: .seconds(3600)) { recorder.append($0) }

        await TrailProgress.reporting(to: reporter, stage: "Calling the tool") {
            await TrailProgress.stage("Starting the device") {
                await TrailProgress.note("The device is booting")
                await TrailProgress.note("The device is booting")
                await TrailProgress.note("The device is ready")
            }
            await TrailProgress.stage("Waiting for the screen to settle", totalSeconds: 60) {}
        }

        let updates = recorder.updates
        #expect(updates.map(\.stage) == [
            "Calling the tool",
            "Starting the device",
            "The device is booting",
            "The device is ready",
            "Calling the tool",
            "Waiting for the screen to settle",
            "Calling the tool",
        ])
        let elapsed = updates.map(\.elapsedSeconds)
        #expect(zip(elapsed, elapsed.dropFirst()).allSatisfy { $0 < $1 })
        let wait = try #require(updates.first { $0.stage == "Waiting for the screen to settle" })
        let total = try #require(wait.totalSeconds)
        #expect(total >= 60 && total <= wait.elapsedSeconds + 60)
        #expect(updates.filter { $0.totalSeconds != nil }.count == 1)
    }

    @Test("a heartbeat repeats the current stage while the operation runs, and stops after")
    func heartbeat() async throws {
        let recorder = Recorder()
        let reporter = TrailProgressReporter(heartbeat: .milliseconds(20)) { recorder.append($0) }

        await TrailProgress.reporting(to: reporter, stage: "Installing the app") {
            while recorder.updates.count < 3 {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let finished = recorder.updates.count
        try await Task.sleep(for: .milliseconds(80))

        #expect(recorder.updates.count == finished)
        #expect(recorder.updates.allSatisfy { $0.stage == "Installing the app" })
    }

    @Test("a stage that throws still ends")
    func throwingStage() async throws {
        struct Failure: Error {}
        let recorder = Recorder()
        let reporter = TrailProgressReporter(heartbeat: .seconds(3600)) { recorder.append($0) }

        await TrailProgress.reporting(to: reporter, stage: "Outer") {
            await #expect(throws: Failure.self) {
                try await TrailProgress.stage("Inner") { throw Failure() }
            }
            await TrailProgress.note("Outer again")
        }

        #expect(recorder.updates.map(\.stage) == ["Outer", "Inner", "Outer", "Outer again"])
    }

    @Test("the device's observed state names the lifecycle stage")
    func deviceStages() {
        func device(_ state: DeviceObservedState, _ readiness: SessionReadiness) -> DeviceDescriptor {
            DeviceDescriptor(
                deviceID: "device",
                reference: "ios-1",
                platform: .ios,
                environment: .simulator,
                name: "iPhone",
                runtime: "iOS",
                observedState: state,
                bootIdentity: nil,
                sessionReadiness: readiness,
                diagnostic: nil,
                observedMonotonicNanoseconds: 1
            )
        }
        let changing = "The device is booting"
        #expect(TrailClient.deviceStage(device(.transitioning, .notProbed), changing: changing) == changing)
        #expect(TrailClient.deviceStage(device(.started, .probing), changing: changing) == "Connecting to the device")
        #expect(TrailClient.deviceStage(device(.started, .ready), changing: changing) == "The device is ready")
        #expect(TrailClient.deviceStage(device(.started, .notProbed), changing: changing) == "The device is running")
        #expect(TrailClient.deviceStage(device(.stopped, .notProbed), changing: changing) == nil)
    }
}
