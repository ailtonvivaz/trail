import Testing
@testable import TrailRuntime

@Suite("Device start coordination")
struct DeviceStartTests {
    @Test("Concurrent callers share one in-flight device start")
    func coalescesConcurrentStarts() async throws {
        let device = try Self.device(nativeID: "coalesced", state: .started)
        let coordinator = DeviceLifecycleCoordinator()
        let probe = StartOperationProbe(result: .init(device: device, alreadyStarted: false))

        let first = Task {
            try await coordinator.start(deviceID: device.deviceID) {
                try await probe.perform()
            }
        }
        await probe.waitUntilInvoked()
        let second = Task {
            try await coordinator.start(deviceID: device.deviceID) {
                try await probe.perform()
            }
        }
        await Task.yield()
        await probe.release()

        let results = try await [first.value, second.value]
        #expect(results.allSatisfy { $0 == results[0] })
        #expect(await probe.invocationCount() == 1)
    }

    @Test("A failed start is removed so a retry can run")
    func failureDoesNotPoisonRetry() async throws {
        let device = try Self.device(nativeID: "retry", state: .started)
        let coordinator = DeviceLifecycleCoordinator()
        let attempts = StartAttemptSequence(
            result: .init(device: device, alreadyStarted: false)
        )

        do {
            _ = try await coordinator.start(deviceID: device.deviceID) {
                try await attempts.perform()
            }
            Issue.record("The first start should fail.")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
        }

        let result = try await coordinator.start(deviceID: device.deviceID) {
            try await attempts.perform()
        }
        #expect(result.device == device)
        #expect(await attempts.invocationCount() == 2)
    }

    private static func device(
        nativeID: String,
        state: DeviceObservedState
    ) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID),
            platform: .iOS,
            environment: .simulator,
            name: nativeID,
            runtime: "iOS Test",
            observedState: state,
            bootIdentity: state == .started ? "boot-\(nativeID)" : nil,
            observedMonotonicNanoseconds: 1
        )
    }
}

private actor StartOperationProbe {
    private let result: DeviceStartResult
    private var count = 0
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false

    init(result: DeviceStartResult) {
        self.result = result
    }

    func perform() async throws -> DeviceStartResult {
        count += 1
        let waiters = arrivalWaiters
        arrivalWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !isReleased {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        return result
    }

    func waitUntilInvoked() async {
        if count > 0 { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func release() {
        isReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func invocationCount() -> Int { count }
}

private actor StartAttemptSequence {
    private let result: DeviceStartResult
    private var count = 0

    init(result: DeviceStartResult) {
        self.result = result
    }

    func perform() throws -> DeviceStartResult {
        count += 1
        if count == 1 {
            throw TrailError(code: .timeout, message: "Injected start timeout.")
        }
        return result
    }

    func invocationCount() -> Int { count }
}
