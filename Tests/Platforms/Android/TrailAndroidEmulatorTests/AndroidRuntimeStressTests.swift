import Testing
import TrailRuntime
import TrailRuntimeTestSupport

@Suite("Android Runtime stress")
struct AndroidRuntimeStressTests {
    @Test("one hundred shared-generation cycles leave no owner or resource behind")
    func oneHundredSharedGenerationCycles() async throws {
        let fixture = try AndroidHardeningFixture()
        let cycleCount = 100

        for index in 0..<cycleCount {
            // Both opens run to completion before any is judged, so a failure in one cannot orphan
            // the handle the other acquired.
            async let first = Self.acquire(fixture, "cycle-\(index)-a")
            async let second = Self.acquire(fixture, "cycle-\(index)-b")
            let results = await [first, second]
            var acquired: [SessionHandle] = []
            for result in results {
                if case .success(let handle) = result { acquired.append(handle) }
            }
            let handles = acquired
            try await closingOnExit({ for handle in handles { await handle.close() } }) {
                let firstHandle = try results[0].get()
                let secondHandle = try results[1].get()

                #expect(firstHandle.access.sessionID == secondHandle.access.sessionID)
                #expect(firstHandle.access.generation == UInt64(index + 1))
                #expect(secondHandle.access.generation == UInt64(index + 1))
                let held = try #require((await fixture.runtime.sessionSnapshots()).first)
                #expect(held.refcount == 2)
                #expect(held.owners.count == 2)

                async let closeFirst: Void = firstHandle.close()
                async let closeSecond: Void = secondHandle.close()
                _ = await (closeFirst, closeSecond)

                let idle = try #require((await fixture.runtime.sessionSnapshots()).first)
                #expect(idle.refcount == 0)
                #expect(idle.owners.isEmpty)
                #expect(idle.claims.isEmpty)
                await fixture.runtime.invalidateSession(
                    deviceID: fixture.device.deviceID,
                    reason: TrailError(
                        code: .deviceChanged,
                        message: "The deterministic Android stress cycle retired its generation."
                    )
                )
            }
        }

        let report = await fixture.runtime.shutdown()
        let events = await fixture.adapter.recordedEvents()
        let ledger = await fixture.adapter.resourceLedger()

        #expect(events.filter { $0.stage == .resolve }.count == cycleCount)
        #expect(events.filter { $0.stage == .create }.count == cycleCount)
        #expect(events.filter { $0.stage == .shutdown }.count == cycleCount)
        #expect(events.filter { $0.stage == .adapterShutdown }.count == 1)
        #expect(report.cleanupFailures.isEmpty)
        #expect(await fixture.runtime.sessionSnapshots().isEmpty)
        #expect(await fixture.adapter.activeSessionCount() == 0)
        #expect(await fixture.adapter.activeSetupResourceCount() == 0)
        #expect(ledger.isEmpty)
    }

    private static func acquire(
        _ fixture: AndroidHardeningFixture,
        _ name: String
    ) async -> Result<SessionHandle, any Error> {
        do {
            return .success(try await fixture.runtime.openSession(
                deviceID: fixture.device.deviceID,
                owner: try AndroidHardeningFixture.owner(name)
            ))
        } catch {
            return .failure(error)
        }
    }

    @Test("A cancellation burst reconciles every owner behind one bounded connection")
    func cancellationBurstIsReconciled() async throws {
        let fixture = try AndroidHardeningFixture()
        let acquisitionCount = 32
        let cancelledCount = acquisitionCount / 2
        let start = FakeStageBarrier(open: false)
        let creation = await fixture.adapter.barrier(for: .create)
        await creation.close()

        let acquisitions = (0..<acquisitionCount).map { index in
            Task<AndroidAcquisitionOutcome, Never> {
                await start.arriveAndWait()
                do {
                    return .opened(try await fixture.runtime.openSession(
                        deviceID: fixture.device.deviceID,
                        owner: try AndroidHardeningFixture.owner("burst-\(index)")
                    ))
                } catch is CancellationError {
                    return .cancelled
                } catch let error as TrailError {
                    return .failed(error.code.rawValue)
                } catch {
                    return .failed(String(reflecting: type(of: error)))
                }
            }
        }

        await start.waitForArrivals(acquisitionCount)
        for task in acquisitions.prefix(cancelledCount) { task.cancel() }
        await start.open()
        await creation.waitForArrivals(1)
        await creation.open()

        var opened: [SessionHandle] = []
        var cancelled = 0
        var failures: [String] = []
        for task in acquisitions {
            switch await task.value {
            case .opened(let handle):
                opened.append(handle)
            case .cancelled:
                cancelled += 1
            case .failed(let description):
                failures.append(description)
            }
        }

        let acquiredHandles = opened
        try await closingOnExit({ for handle in acquiredHandles { await handle.close() } }) {
            #expect(cancelled == cancelledCount)
            #expect(opened.count == acquisitionCount - cancelledCount)
            #expect(failures.isEmpty)
            #expect(await fixture.adapter.createCount() == 1)
            #expect(await fixture.adapter.activeSessionCount() == 1)
            let held = try #require((await fixture.runtime.sessionSnapshots()).first)
            #expect(held.refcount == opened.count)
            #expect(held.owners.count == opened.count)
            #expect(Set(opened.map { $0.access.sessionID }).count == 1)
            #expect(Set(opened.map { $0.access.generation }) == [1])

            await withDiscardingTaskGroup { group in
                for handle in acquiredHandles {
                    group.addTask { await handle.close() }
                }
            }
            let idle = try #require((await fixture.runtime.sessionSnapshots()).first)
            #expect(idle.refcount == 0)
            #expect(idle.owners.isEmpty)
        }

        let report = await fixture.runtime.shutdown()
        let ledger = await fixture.adapter.resourceLedger()
        #expect(report.cleanupFailures.isEmpty)
        #expect(await fixture.runtime.sessionSnapshots().isEmpty)
        #expect(await fixture.adapter.activeSessionCount() == 0)
        #expect(await fixture.adapter.activeSetupResourceCount() == 0)
        #expect(ledger.isEmpty)
    }
}

private enum AndroidAcquisitionOutcome: Sendable {
    case opened(SessionHandle)
    case cancelled
    case failed(String)
}
