import Testing
@testable import TrailDaemon
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailTools

@Suite("Daemon Camera lifecycle controller")
struct DaemonCameraControllerTests {
    @Test("video swap reuses one lease, release detaches, and restart reacquires")
    func retainedLifecycle() async throws {
        let fixture = try Self.makeFixture(suffix: "retained")
        let firstSource = try CameraSource(kind: .video, path: "/tmp/first.mov")
        let secondSource = try CameraSource(kind: .webcam, webcamID: "camera-1")
        let firstSelection = try Self.selection(firstSource, suffix: "first")
        let secondSelection = try Self.selection(secondSource, suffix: "second")

        _ = try await fixture.controller.setSource(
            deviceID: fixture.device.deviceID,
            selection: firstSelection,
            owner: Self.owner(suffix: "set"),
        )
        let firstOwnership = try #require(
            await fixture.controller.ownership(deviceID: fixture.device.deviceID),
        )
        #expect(await fixture.controller.hasRetainedLease(deviceID: fixture.device.deviceID))
        try await Self.expectLeaseCount(1, fixture: fixture)

        let health = try await fixture.controller.runtimeHealth(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(suffix: "health"),
            expectedOwnership: firstOwnership,
        )
        let confirmation = try await fixture.controller.confirmActive(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(suffix: "confirm"),
            expectedOwnership: firstOwnership,
        )
        #expect(health.healthy)
        #expect(confirmation.confirmed)
        try await Self.expectLeaseCount(1, fixture: fixture)

        _ = try await fixture.controller.swapSource(
            deviceID: fixture.device.deviceID,
            selection: secondSelection,
            owner: Self.owner(suffix: "swap"),
            expectedOwnership: firstOwnership,
        )
        try await Self.expectLeaseCount(1, fixture: fixture)

        let released = try await fixture.controller.releaseRuntime(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(suffix: "release"),
            expectedOwnership: firstOwnership,
        )
        #expect(released.report.current.state == .pending)
        #expect(await !(fixture.controller.hasRetainedLease(deviceID: fixture.device.deviceID)))
        try await Self.expectLeaseCount(0, fixture: fixture)

        let detachedOwnership = try #require(
            await fixture.controller.ownership(deviceID: fixture.device.deviceID),
        )
        _ = try await fixture.controller.restartRuntime(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(suffix: "restart"),
            expectedOwnership: detachedOwnership,
        )
        #expect(await fixture.controller.hasRetainedLease(deviceID: fixture.device.deviceID))
        try await Self.expectLeaseCount(1, fixture: fixture)

        _ = try await fixture.controller.clear(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(suffix: "clear"),
            expectedOwnership: detachedOwnership,
        )
        #expect(await fixture.controller.ownership(deviceID: fixture.device.deviceID) == nil)
        try await Self.expectLeaseCount(0, fixture: fixture)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("active static image keeps intent but no persistent Session lease")
    func staticImageDetaches() async throws {
        let fixture = try Self.makeFixture(suffix: "image")
        let image = try CameraSource(kind: .image, path: "/tmp/source.png")
        let selection = try Self.selection(image, suffix: "image")
        await fixture.backend.makeNextSetPending()

        _ = try await fixture.controller.setSource(
            deviceID: fixture.device.deviceID,
            selection: selection,
            owner: Self.owner(suffix: "image"),
        )
        #expect(await fixture.controller.hasRetainedLease(deviceID: fixture.device.deviceID))
        try await Self.expectLeaseCount(1, fixture: fixture)

        let confirmed = try await fixture.controller.confirmActive(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(suffix: "image-confirm"),
        )

        #expect(confirmed.confirmed)
        #expect(confirmed.runtime.activeSource == image)
        #expect(await fixture.controller.ownership(deviceID: fixture.device.deviceID) != nil)
        #expect(await !(fixture.controller.hasRetainedLease(deviceID: fixture.device.deviceID)))
        try await Self.expectLeaseCount(0, fixture: fixture)

        _ = try await fixture.controller.clear(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(suffix: "image-clear"),
        )
        #expect(await fixture.backend.clearCallCount() == 1)
        // The person's own clear forgets the choice: it is not a cleanup.
        #expect(await fixture.backend.cleanupCallCount() == 0)
        #expect(await fixture.controller.ownership(deviceID: fixture.device.deviceID) == nil)
        try await Self.expectLeaseCount(0, fixture: fixture)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("stale ownership cannot mutate a newer Camera generation")
    func staleOwnershipIsRejected() async throws {
        let fixture = try Self.makeFixture(suffix: "stale")
        let source = try CameraSource(kind: .video, path: "/tmp/stale.mov")
        let selection = try Self.selection(source, suffix: "stale")
        _ = try await fixture.controller.setSource(
            deviceID: fixture.device.deviceID,
            selection: selection,
            owner: Self.owner(suffix: "stale-set"),
        )
        let current = try #require(
            await fixture.controller.ownership(deviceID: fixture.device.deviceID),
        )
        let stale = DaemonCameraController.LeaseOwnership(
            deviceID: current.deviceID,
            daemonBootID: current.daemonBootID,
            sessionID: current.sessionID,
            generation: current.generation &+ 1,
        )

        do {
            _ = try await fixture.controller.restartRuntime(
                deviceID: fixture.device.deviceID,
                owner: Self.owner(suffix: "stale-restart"),
                expectedOwnership: stale,
            )
            Issue.record("A stale Camera owner must not reach the provider")
        } catch let error as TrailError {
            #expect(error.code == .sessionStale)
        }
        #expect(await fixture.backend.restartCallCount() == 0)
        try await Self.expectLeaseCount(1, fixture: fixture)

        await fixture.controller.shutdown()
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("typed cold-boot clear failure preserves the real source and retained lease")
    func typedClearFailurePreservesIntent() async throws {
        let fixture = try Self.makeFixture(suffix: "clear-cold-boot")
        let source = try CameraSource(kind: .webcam, webcamID: "webcam1")
        _ = try await fixture.controller.setSource(
            deviceID: fixture.device.deviceID,
            selection: Self.selection(source, suffix: "clear-cold-boot"),
            owner: Self.owner(suffix: "clear-cold-boot-set"),
        )
        let ownership = try #require(
            await fixture.controller.ownership(deviceID: fixture.device.deviceID),
        )
        let expected = TrailError(
            code: .capabilityUnavailable,
            message: "Clearing this Camera source requires a cold boot.",
            details: [
                .init(key: "operation", value: "clear"),
                .init(key: "reason", value: "cold_boot_required"),
                .init(key: "requiredFlag", value: "-camera-back imagefile:/trail/source.png"),
            ],
        )
        await fixture.backend.failNextClear(with: expected)

        do {
            _ = try await fixture.controller.clear(
                deviceID: fixture.device.deviceID,
                owner: Self.owner(suffix: "clear-cold-boot-fail"),
                expectedOwnership: ownership,
            )
            Issue.record("The controller must preserve a typed cold-boot clear failure")
        } catch let error as TrailError {
            #expect(error == expected)
        }

        #expect(
            await fixture.controller.ownership(deviceID: fixture.device.deviceID) == ownership,
        )
        #expect(await fixture.controller.hasRetainedLease(deviceID: fixture.device.deviceID))
        let runtime = await fixture.backend.runtimeSnapshot()
        #expect(runtime.activeSource == source)
        try await Self.expectLeaseCount(1, fixture: fixture)

        _ = try await fixture.controller.clear(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(suffix: "clear-cold-boot-cleanup"),
            expectedOwnership: ownership,
        )
        #expect(await fixture.controller.ownership(deviceID: fixture.device.deviceID) == nil)
        try await Self.expectLeaseCount(0, fixture: fixture)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("a clear that waits for the device restart is accepted and lets go of the Camera")
    func clearWaitingForRestartIsAccepted() async throws {
        let fixture = try Self.makeFixture(suffix: "clear-restart")
        let source = try CameraSource(kind: .webcam, webcamID: "webcam1")
        _ = try await fixture.controller.setSource(
            deviceID: fixture.device.deviceID,
            selection: Self.selection(source, suffix: "clear-restart"),
            owner: Self.owner(suffix: "clear-restart-set"),
        )
        let ownership = try #require(
            await fixture.controller.ownership(deviceID: fixture.device.deviceID),
        )
        await fixture.backend.makeNextClearWaitForRestart()

        let result = try await fixture.controller.clear(
            deviceID: fixture.device.deviceID,
            owner: Self.owner(suffix: "clear-restart-clear"),
            expectedOwnership: ownership,
        )

        #expect(result.report.current.diagnostic?.code == "android_camera_clear_requires_cold_boot")
        #expect(await fixture.controller.ownership(deviceID: fixture.device.deviceID) == nil)
        try await Self.expectLeaseCount(0, fixture: fixture)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("cancel and repeated shutdown converge on one cleanup and no leaked lease")
    func cancellationAndShutdown() async throws {
        let fixture = try Self.makeFixture(suffix: "cancel")
        await fixture.backend.blockNextSet()
        let source = try CameraSource(kind: .video, path: "/tmp/cancel.mov")
        let selection = try Self.selection(source, suffix: "cancel")
        let setTask = Task {
            try await fixture.controller.setSource(
                deviceID: fixture.device.deviceID,
                selection: selection,
                owner: Self.owner(suffix: "cancel-set"),
            )
        }
        await fixture.backend.waitUntilSetStarted()
        let cancelTask = Task {
            try await fixture.controller.cancel(deviceID: fixture.device.deviceID)
        }
        for _ in 0 ..< 1000 {
            if await fixture.controller.isTerminationPending(deviceID: fixture.device.deviceID) {
                break
            }
            await Task.yield()
        }
        #expect(await fixture.controller.isTerminationPending(deviceID: fixture.device.deviceID))
        await fixture.backend.resumeSet()

        try await cancelTask.value
        do {
            _ = try await setTask.value
            Issue.record("The cancelled Camera set must fail")
        } catch let error as TrailError {
            #expect(error.code == .cancelled)
        }
        #expect(await fixture.backend.clearCallCount() == 1)
        try await Self.expectLeaseCount(0, fixture: fixture)

        _ = try await fixture.controller.setSource(
            deviceID: fixture.device.deviceID,
            selection: selection,
            owner: Self.owner(suffix: "shutdown-set"),
        )
        let firstShutdown = Task { await fixture.controller.shutdown() }
        let secondShutdown = Task { await fixture.controller.shutdown() }
        await firstShutdown.value
        await secondShutdown.value
        #expect(await fixture.backend.clearCallCount() == 2)
        // Cancel and shutdown are cleanups nobody asked for: the person's choice is kept.
        #expect(await fixture.backend.cleanupCallCount() == 2)
        try await Self.expectLeaseCount(0, fixture: fixture)

        await #expect(throws: TrailError.self) {
            _ = try await fixture.controller.setSource(
                deviceID: fixture.device.deviceID,
                selection: selection,
                owner: Self.owner(suffix: "after-shutdown"),
            )
        }
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("every lifecycle operation publishes the Camera state it leaves the device in")
    func operationsPublishState() async throws {
        let fixture = try Self.makeFixture(suffix: "publish")
        let deviceID = fixture.device.deviceID
        let states = fixture.controller.states
        var changes = states.changes(for: deviceID).makeAsyncIterator()
        #expect(states.latest(for: deviceID) == nil)

        let source = try CameraSource(kind: .video, path: "/tmp/publish.mov")
        _ = try await fixture.controller.setSource(
            deviceID: deviceID,
            selection: Self.selection(source, suffix: "publish"),
            owner: Self.owner(suffix: "publish-set"),
        )
        let afterSet = try #require(states.latest(for: deviceID))
        #expect(afterSet.runtime.state == .active)
        #expect(afterSet.runtime.activeSource == source)
        #expect(afterSet.healthy)
        let firstChange = await changes.next()
        #expect(firstChange?.runtime.state == .active)

        _ = try await fixture.controller.clear(
            deviceID: deviceID,
            owner: Self.owner(suffix: "publish-clear"),
        )
        #expect(states.latest(for: deviceID)?.runtime.state == .off)
        let secondChange = await changes.next()
        #expect(secondChange?.runtime.state == .off)
        #expect(await fixture.backend.healthCallCount() == 0)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("every new observer reads the device once, and never makes a mutation conflict")
    func observerReadNeverConflicts() async throws {
        let fixture = try Self.makeFixture(suffix: "observer")
        let deviceID = fixture.device.deviceID
        await fixture.backend.blockNextHealth()
        let observed = Task {
            try await fixture.controller.observedState(
                deviceID: deviceID,
                owner: Self.owner(suffix: "observer-read"),
            )
        }
        await fixture.backend.waitUntilHealthStarted()

        // A mutation that arrives during the observer's read waits for it instead of claimConflict.
        let source = try CameraSource(kind: .video, path: "/tmp/observer.mov")
        let selection = try Self.selection(source, suffix: "observer")
        let set = Task {
            try await fixture.controller.setSource(
                deviceID: deviceID,
                selection: selection,
                owner: Self.owner(suffix: "observer-set"),
            )
        }
        for _ in 0 ..< 200 { await Task.yield() }
        await fixture.backend.resumeHealth()

        let first = try await observed.value
        #expect(first.runtime.state == .off)
        let mutation = try await set.value
        #expect(mutation.report.current.state == .active)
        #expect(fixture.controller.states.latest(for: deviceID)?.runtime.state == .active)

        // The producer dies on its own: the held state still says healthy. A new observer reads
        // the device again instead of trusting it, and the topic follows.
        await fixture.backend.failProducer()
        #expect(fixture.controller.states.latest(for: deviceID)?.healthy == true)
        let again = try await fixture.controller.observedState(
            deviceID: deviceID,
            owner: Self.owner(suffix: "observer-again"),
        )
        #expect(again.runtime.activeSource == source)
        #expect(!again.healthy)
        #expect(fixture.controller.states.latest(for: deviceID)?.healthy == false)
        #expect(await fixture.backend.healthCallCount() == 2)

        await fixture.controller.shutdown()
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("an observer that finds a restored live source becomes its lease")
    func observerAdoptsRestoredSource() async throws {
        let fixture = try Self.makeFixture(suffix: "adopt")
        let deviceID = fixture.device.deviceID
        let source = try CameraSource(kind: .video, path: "/tmp/adopt.mov")
        await fixture.backend.seed(CameraRuntimeSnapshot(
            state: .pending,
            pendingSource: source,
            applicationID: "com.example.Adopt",
            diagnostic: SafeDiagnostic(
                code: "ios_camera_app_relaunch_required",
                message: "Relaunch the target app to activate the Camera hook.",
            ),
        ))
        #expect(await !(fixture.controller.hasRetainedLease(deviceID: deviceID)))

        let observed = try await fixture.controller.observedState(
            deviceID: deviceID,
            owner: Self.owner(suffix: "adopt-read"),
        )
        #expect(observed.runtime.state == .pending)
        #expect(await fixture.controller.hasRetainedLease(deviceID: deviceID))
        try await Self.expectLeaseCount(1, fixture: fixture)

        await fixture.controller.shutdown()
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("an observer that finds nothing, or a still image, holds no lease")
    func observerDoesNotAdoptOffOrImage() async throws {
        let fixture = try Self.makeFixture(suffix: "no-adopt")
        let deviceID = fixture.device.deviceID
        _ = try await fixture.controller.observedState(
            deviceID: deviceID,
            owner: Self.owner(suffix: "no-adopt-off"),
        )
        #expect(await !(fixture.controller.hasRetainedLease(deviceID: deviceID)))

        let image = try CameraSource(kind: .image, path: "/tmp/no-adopt.png")
        await fixture.backend.seed(CameraRuntimeSnapshot(
            state: .active,
            activeSource: image,
            applicationID: "com.example.Adopt",
        ))
        _ = try await fixture.controller.observedState(
            deviceID: deviceID,
            owner: Self.owner(suffix: "no-adopt-image"),
        )
        #expect(await !(fixture.controller.hasRetainedLease(deviceID: deviceID)))

        await fixture.controller.shutdown()
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("a request cancelled while it waits for an observer's read never applies")
    func cancelledWhileWaitingForObserverNeverApplies() async throws {
        let fixture = try Self.makeFixture(suffix: "cancel-wait")
        let deviceID = fixture.device.deviceID
        await fixture.backend.blockNextHealth()
        let observed = Task {
            try await fixture.controller.observedState(
                deviceID: deviceID,
                owner: Self.owner(suffix: "cancel-wait-read"),
            )
        }
        await fixture.backend.waitUntilHealthStarted()

        let source = try CameraSource(kind: .video, path: "/tmp/cancel-wait.mov")
        let selection = try Self.selection(source, suffix: "cancel-wait")
        let set = Task {
            try await fixture.controller.setSource(
                deviceID: deviceID,
                selection: selection,
                owner: Self.owner(suffix: "cancel-wait-set"),
            )
        }
        for _ in 0 ..< 200 { await Task.yield() }
        set.cancel()
        await fixture.backend.resumeHealth()
        _ = try await observed.value

        switch await set.result {
        case .success:
            Issue.record("A Camera set cancelled while it waited must not apply")
        case let .failure(error):
            #expect(error is CancellationError)
        }
        #expect(await fixture.backend.runtimeSnapshot().state == .off)
        #expect(fixture.controller.states.latest(for: deviceID)?.runtime.state == .off)
        try await Self.expectLeaseCount(0, fixture: fixture)

        await fixture.controller.shutdown()
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("a termination whose cleanup fails publishes an unknown, unhealthy state")
    func failedCleanupPublishesUnknownState() async throws {
        let fixture = try Self.makeFixture(suffix: "cleanup-fail")
        let deviceID = fixture.device.deviceID
        await fixture.backend.blockNextSet()
        let source = try CameraSource(kind: .video, path: "/tmp/cleanup-fail.mov")
        let selection = try Self.selection(source, suffix: "cleanup-fail")
        let setTask = Task {
            try await fixture.controller.setSource(
                deviceID: deviceID,
                selection: selection,
                owner: Self.owner(suffix: "cleanup-fail-set"),
            )
        }
        await fixture.backend.waitUntilSetStarted()
        await fixture.backend.failNextClear(with: TrailError(
            code: .internal,
            message: "The provider could not stop the producer.",
        ))
        let cancelTask = Task {
            try await fixture.controller.cancel(deviceID: deviceID)
        }
        for _ in 0 ..< 1000 {
            if await fixture.controller.isTerminationPending(deviceID: deviceID) { break }
            await Task.yield()
        }
        await fixture.backend.resumeSet()

        await #expect(throws: TrailError.self) { try await cancelTask.value }
        await #expect(throws: TrailError.self) { _ = try await setTask.value }
        #expect(await fixture.controller.ownership(deviceID: deviceID) == nil)
        let published = try #require(fixture.controller.states.latest(for: deviceID))
        #expect(!published.healthy)
        #expect(published.runtime.state == .failed)
        #expect(published.runtime.diagnostic?.code == DaemonCameraController.cleanupUnknownCode)

        await fixture.controller.shutdown()
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("a device that stops or boots again outside an operation leaves a failed Camera state")
    func deviceStopOrRestartFailsLiveState() async throws {
        let fixture = try Self.makeFixture(suffix: "device-gone")
        let deviceID = fixture.device.deviceID
        let source = try CameraSource(kind: .video, path: "/tmp/device-gone.mov")
        _ = try await fixture.controller.setSource(
            deviceID: deviceID,
            selection: Self.selection(source, suffix: "device-gone"),
            owner: Self.owner(suffix: "device-gone-set"),
        )
        let states = fixture.controller.states
        #expect(states.latest(for: deviceID)?.runtime.state == .active)

        // Same boot: nothing changes.
        await fixture.controller.devicesObserved(
            try Self.catalog(fixture, state: .started, boot: "boot-a"),
        )
        await fixture.controller.devicesObserved(
            try Self.catalog(fixture, state: .started, boot: "boot-a"),
        )
        #expect(states.latest(for: deviceID)?.healthy == true)

        // Booted again outside Trail.
        await fixture.controller.devicesObserved(
            try Self.catalog(fixture, state: .started, boot: "boot-b"),
        )
        let restarted = try #require(states.latest(for: deviceID))
        #expect(!restarted.healthy)
        #expect(restarted.runtime.state == .failed)
        #expect(restarted.runtime.diagnostic?.code == DaemonCameraController.deviceRestartedCode)
        // The reboot ended the Session of the retained lease, as a stop does: the lease goes.
        #expect(await fixture.controller.ownership(deviceID: deviceID) == nil)
        await fixture.controller.waitForDeviceStopReleases()
        try await Self.expectLeaseCount(0, fixture: fixture)
        #expect(await fixture.backend.runtimeSnapshot().state == .pending)
        try await Self.waitUntil { await fixture.backend.healthSubscriberCount() == 0 }

        // A source started again, then the device stops.
        _ = try await fixture.controller.setSource(
            deviceID: deviceID,
            selection: Self.selection(source, suffix: "device-gone"),
            owner: Self.owner(suffix: "device-gone-set-again"),
        )
        #expect(states.latest(for: deviceID)?.healthy == true)
        await fixture.controller.devicesObserved(
            try Self.catalog(fixture, state: .stopped, boot: nil),
        )
        let stopped = try #require(states.latest(for: deviceID))
        #expect(!stopped.healthy)
        #expect(stopped.runtime.diagnostic?.code == DaemonCameraController.deviceStoppedCode)
        // The stop ended the Session: the entry goes and its lease is released, after the
        // provider was asked to stop its host-side producer.
        #expect(await fixture.controller.ownership(deviceID: deviceID) == nil)
        await fixture.controller.waitForDeviceStopReleases()
        try await Self.expectLeaseCount(0, fixture: fixture)
        #expect(await fixture.backend.runtimeSnapshot().state == .pending)
        try await Self.waitUntil { await fixture.backend.healthSubscriberCount() == 0 }
        // A later catalog with the device still stopped publishes nothing new.
        await fixture.controller.devicesObserved(
            try Self.catalog(fixture, state: .stopped, boot: nil),
        )
        #expect(states.latest(for: deviceID) == stopped)

        await fixture.controller.shutdown()
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("a producer that dies on its own reaches the topic without a read, and the watch ends with the lease")
    func producerFailurePublishesWithoutRead() async throws {
        let fixture = try Self.makeFixture(suffix: "producer-dies")
        let deviceID = fixture.device.deviceID
        let source = try CameraSource(kind: .video, path: "/tmp/producer-dies.mov")
        _ = try await fixture.controller.setSource(
            deviceID: deviceID,
            selection: Self.selection(source, suffix: "producer-dies"),
            owner: Self.owner(suffix: "producer-dies-set"),
        )
        let states = fixture.controller.states
        #expect(states.latest(for: deviceID)?.healthy == true)
        try await Self.waitUntil { await fixture.backend.healthSubscriberCount() == 1 }

        // The Mac camera is unplugged: the provider says so, nobody reads.
        await fixture.backend.failProducerAndSignal()
        try await Self.waitUntil { states.latest(for: deviceID)?.healthy == false }
        let failed = try #require(states.latest(for: deviceID))
        #expect(failed.runtime.state == .failed)
        #expect(failed.runtime.activeSource == source)
        #expect(await fixture.backend.healthCallCount() == 0)
        #expect(await fixture.controller.hasRetainedLease(deviceID: deviceID))
        try await Self.expectLeaseCount(1, fixture: fixture)

        // Releasing the producer detaches the lease, and its watch with it.
        _ = try await fixture.controller.releaseRuntime(
            deviceID: deviceID,
            owner: Self.owner(suffix: "producer-dies-release"),
        )
        try await Self.waitUntil { await fixture.backend.healthSubscriberCount() == 0 }

        await fixture.controller.shutdown()
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("a producer change during an operation on its lease is read again when the operation ends")
    func producerChangeDuringOperationIsReadAgain() async throws {
        let fixture = try Self.makeFixture(suffix: "producer-dirty")
        let deviceID = fixture.device.deviceID
        let source = try CameraSource(kind: .video, path: "/tmp/producer-dirty.mov")
        _ = try await fixture.controller.setSource(
            deviceID: deviceID,
            selection: Self.selection(source, suffix: "producer-dirty"),
            owner: Self.owner(suffix: "producer-dirty-set"),
        )
        try await Self.waitUntil { await fixture.backend.healthSubscriberCount() == 1 }

        // A health read takes its healthy verdict; the producer dies before the read returns.
        await fixture.backend.blockNextHealthAfterRead()
        let read = Task {
            try await fixture.controller.runtimeHealth(
                deviceID: deviceID,
                owner: Self.owner(suffix: "producer-dirty-read"),
            )
        }
        await fixture.backend.waitUntilHealthStarted()
        await fixture.backend.failProducerAndSignal()
        try await Self.waitUntil {
            await fixture.controller.isProducerHealthDirty(deviceID: deviceID)
        }
        await fixture.backend.resumeHealth()
        let stale = try await read.value
        #expect(stale.healthy)

        // The deferred change is not lost: the lease is read again and the topic says failed.
        let states = fixture.controller.states
        try await Self.waitUntil { states.latest(for: deviceID)?.healthy == false }
        #expect(states.latest(for: deviceID)?.runtime.state == .failed)
        #expect(await fixture.backend.healthCallCount() == 2)
        #expect(await !(fixture.controller.isProducerHealthDirty(deviceID: deviceID)))
        try await Self.expectLeaseCount(1, fixture: fixture)

        await fixture.controller.shutdown()
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("an operation after a device stop waits for the late release of the old lease")
    func operationWaitsForStoppedDeviceRelease() async throws {
        let fixture = try Self.makeFixture(suffix: "late-release")
        let deviceID = fixture.device.deviceID
        let source = try CameraSource(kind: .video, path: "/tmp/late-release.mov")
        let selection = try Self.selection(source, suffix: "late-release")
        _ = try await fixture.controller.setSource(
            deviceID: deviceID,
            selection: selection,
            owner: Self.owner(suffix: "late-release-set"),
        )
        await fixture.backend.blockNextRelease()
        await fixture.controller.devicesObserved(
            try Self.catalog(fixture, state: .stopped, boot: nil),
        )
        await fixture.backend.waitUntilReleaseStarted()

        // The device is back and a new source arrives while the old lease is still releasing.
        let set = Task {
            try await fixture.controller.setSource(
                deviceID: deviceID,
                selection: selection,
                owner: Self.owner(suffix: "late-release-set-again"),
            )
        }
        for _ in 0 ..< 200 { await Task.yield() }
        #expect(await fixture.backend.setCallCount() == 1)
        await fixture.backend.resumeRelease()

        let result = try await set.value
        #expect(result.report.current.state == .active)
        await fixture.controller.waitForDeviceStopReleases()
        // The late release ran before the new producer, never after it.
        #expect(await fixture.backend.runtimeSnapshot().state == .active)
        #expect(await fixture.controller.hasRetainedLease(deviceID: deviceID))
        try await Self.expectLeaseCount(1, fixture: fixture)

        await fixture.controller.shutdown()
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("a backend without producer events leaves the topic to operations")
    func missingProducerEventsKeepOperationsWorking() async throws {
        let fixture = try Self.makeFixture(suffix: "no-events", producerEvents: false)
        let deviceID = fixture.device.deviceID
        let source = try CameraSource(kind: .webcam, webcamID: "camera-1")
        let result = try await fixture.controller.setSource(
            deviceID: deviceID,
            selection: Self.selection(source, suffix: "no-events"),
            owner: Self.owner(suffix: "no-events-set"),
        )
        #expect(result.report.current.state == .active)
        #expect(await fixture.controller.hasRetainedLease(deviceID: deviceID))
        #expect(await fixture.backend.healthSubscriberCount() == 0)

        await fixture.controller.shutdown()
        _ = await fixture.runtimeService.shutdown()
    }

    /// Waits for work the controller does off its caller (a producer watch, a release).
    private static func waitUntil(
        _ condition: @Sendable () async -> Bool,
    ) async throws {
        for _ in 0 ..< 2_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("The condition was not reached in time.")
    }

    private static func catalog(
        _ fixture: Fixture,
        state: DeviceObservedState,
        boot: String?,
    ) throws -> DeviceDiscoverySnapshot {
        let device = try DeviceDescriptor(
            deviceID: fixture.device.deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Camera iPhone",
            runtime: "iOS Test",
            observedState: state,
            bootIdentity: boot,
            observedMonotonicNanoseconds: 2,
        )
        return DeviceDiscoverySnapshot(devices: [device], diagnostics: [])
    }

    private struct Fixture: Sendable {
        let device: DeviceDescriptor
        let runtimeService: DaemonRuntimeService
        let backend: CameraBackendProbe
        let controller: DaemonCameraController
    }

    private static func makeFixture(
        suffix: String,
        producerEvents: Bool = true,
    ) throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(
                namespace: .iOSSimulator,
                nativeIdentifier: "camera-controller-\(suffix)",
            ),
            platform: .iOS,
            environment: .simulator,
            name: "Camera iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: "camera-boot-\(suffix)",
            observedMonotonicNanoseconds: 1,
        )
        let runtimeService = try DaemonRuntimeService(
            daemonBootID: "daemon-camera-\(suffix)",
            adapters: [FakeSessionAdapter(devices: [device])],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator(),
        )
        let backend = CameraBackendProbe()
        let healthChanges: DaemonCameraController.Backend.HealthChanges
        if producerEvents {
            healthChanges = { @Sendable access in await backend.healthChanges(access: access) }
        } else {
            healthChanges = DaemonCameraController.Backend.healthChangesUnavailable
        }
        let controller = DaemonCameraController(
            runtimeService: runtimeService,
            backend: DaemonCameraController.Backend(
                setSource: { selection, access in
                    try await backend.setSource(selection, access: access)
                },
                clear: { access in try await backend.clear(access: access) },
                cleanup: { access in try await backend.cleanup(access: access) },
                health: { access in await backend.health(access: access) },
                restartRuntime: { access in await backend.restart(access: access) },
                releaseRuntime: { access in await backend.release(access: access) },
                confirmActive: { access in await backend.confirm(access: access) },
                healthChanges: healthChanges,
            ),
        )
        return Fixture(
            device: device,
            runtimeService: runtimeService,
            backend: backend,
            controller: controller,
        )
    }

    private static func owner(suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "camera-controller-tests",
            operation: "tools.camera.lifecycle",
            correlationID: "camera-\(suffix)",
        )
    }

    private static func selection(
        _ source: CameraSource,
        suffix: String,
    ) throws -> CameraSourceSelection {
        try CameraSourceSelection(source: source, applicationID: "com.example.\(suffix)")
    }

    private static func expectLeaseCount(_ count: Int, fixture: Fixture) async throws {
        let session = try #require(await fixture.runtimeService.sessionSnapshots().first)
        #expect(session.refcount == count)
        #expect(session.owners.count == count)
    }
}

private actor CameraBackendProbe {
    private var runtime = CameraRuntimeSnapshot(state: .off)
    private var clearCalls = 0
    private var cleanupCalls = 0
    private var restartCalls = 0
    private var nextClearFailure: TrailError?
    private var nextClearWaitsForRestart = false
    private var blockSet = false
    private var nextSetIsPending = false
    private var blockedSet: CheckedContinuation<Void, Never>?
    private var setStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var healthCalls = 0
    private var blockHealth = false
    private var blockedHealth: CheckedContinuation<Void, Never>?
    private var healthStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var healthSubscribers: [UInt64: HealthSubscriber] = [:]
    private var nextHealthSubscriberID: UInt64 = 0
    private var blockHealthAfterRead = false
    private var setCalls = 0
    private var blockRelease = false
    private var blockedRelease: CheckedContinuation<Void, Never>?
    private var releaseStartWaiters: [CheckedContinuation<Void, Never>] = []

    private struct HealthSubscriber {
        let access: DeviceSessionAccess
        let continuation: AsyncStream<CameraRuntimeHealthResult>.Continuation
    }

    /// A source the provider already holds without this controller having started it (restored
    /// from a saved selection after a daemon restart).
    func seed(_ restored: CameraRuntimeSnapshot) { runtime = restored }

    func blockNextHealth() { blockHealth = true }
    /// The next health read takes its verdict, then holds it until `resumeHealth`: a producer
    /// change during the hold is newer than the verdict the read returns.
    func blockNextHealthAfterRead() { blockHealthAfterRead = true }
    func blockNextRelease() { blockRelease = true }
    func setCallCount() -> Int { setCalls }

    func waitUntilReleaseStarted() async {
        guard blockedRelease == nil else { return }
        await withCheckedContinuation { continuation in
            releaseStartWaiters.append(continuation)
        }
    }

    func resumeRelease() {
        blockedRelease?.resume()
        blockedRelease = nil
    }

    /// The provider's producer events for one lease, as the iOS provider opens them.
    func healthChanges(access: DeviceSessionAccess) -> AsyncStream<CameraRuntimeHealthResult> {
        let (stream, continuation) = AsyncStream<CameraRuntimeHealthResult>.makeStream()
        nextHealthSubscriberID += 1
        let id = nextHealthSubscriberID
        healthSubscribers[id] = HealthSubscriber(access: access, continuation: continuation)
        continuation.onTermination = { _ in
            Task { await self.removeHealthSubscriber(id) }
        }
        return stream
    }

    func healthSubscriberCount() -> Int { healthSubscribers.count }

    /// The producer stops on its own and the provider says so, with no read.
    func failProducerAndSignal() {
        failProducer()
        for subscriber in healthSubscribers.values {
            subscriber.continuation.yield(CameraRuntimeHealthResult(
                deviceID: subscriber.access.deviceID,
                sessionID: subscriber.access.sessionID,
                generation: subscriber.access.generation,
                healthy: false,
                runtime: runtime,
            ))
        }
    }

    private func removeHealthSubscriber(_ id: UInt64) {
        healthSubscribers.removeValue(forKey: id)
    }

    func waitUntilHealthStarted() async {
        guard blockedHealth == nil else { return }
        await withCheckedContinuation { continuation in
            healthStartWaiters.append(continuation)
        }
    }

    func resumeHealth() {
        blockedHealth?.resume()
        blockedHealth = nil
    }

    func healthCallCount() -> Int { healthCalls }

    func blockNextSet() { blockSet = true }
    func makeNextSetPending() { nextSetIsPending = true }
    func failNextClear(with error: TrailError) { nextClearFailure = error }
    func makeNextClearWaitForRestart() { nextClearWaitsForRestart = true }

    func waitUntilSetStarted() async {
        guard blockedSet == nil else { return }
        await withCheckedContinuation { continuation in
            setStartWaiters.append(continuation)
        }
    }

    func resumeSet() {
        blockedSet?.resume()
        blockedSet = nil
    }

    func setSource(
        _ selection: CameraSourceSelection,
        access: DeviceSessionAccess,
    ) async throws -> CameraMutationResult {
        setCalls += 1
        if blockSet {
            blockSet = false
            let waiters = setStartWaiters
            setStartWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            await withCheckedContinuation { continuation in blockedSet = continuation }
        }
        let previous = runtime
        if nextSetIsPending {
            nextSetIsPending = false
            runtime = CameraRuntimeSnapshot(
                state: .pending,
                pendingSource: selection.source,
                applicationID: selection.applicationID,
            )
        } else {
            runtime = CameraRuntimeSnapshot(
                state: .active,
                activeSource: selection.source,
                applicationID: selection.applicationID,
            )
        }
        return mutation(.setSource, previous: previous, current: runtime, access: access)
    }

    /// A cleanup clears like the person's clear (counted in both) but keeps their choice.
    func cleanup(access: DeviceSessionAccess) throws -> CameraMutationResult {
        cleanupCalls += 1
        return try clear(access: access)
    }

    func cleanupCallCount() -> Int { cleanupCalls }

    func clear(access: DeviceSessionAccess) throws -> CameraMutationResult {
        clearCalls += 1
        if let nextClearFailure {
            self.nextClearFailure = nil
            throw nextClearFailure
        }
        let previous = runtime
        if nextClearWaitsForRestart, let active = runtime.activeSource {
            nextClearWaitsForRestart = false
            // Android: the boot keeps the source until the approved restart.
            runtime = CameraRuntimeSnapshot(
                state: .active,
                activeSource: active,
                applicationID: runtime.applicationID,
                diagnostic: SafeDiagnostic(
                    code: "android_camera_clear_requires_cold_boot",
                    message: "The Android Camera stays on this source until the device restarts.",
                ),
            )
            return mutation(.clear, previous: previous, current: runtime, access: access)
        }
        runtime = CameraRuntimeSnapshot(state: .off)
        return mutation(.clear, previous: previous, current: runtime, access: access)
    }

    func restart(access: DeviceSessionAccess) -> CameraMutationResult {
        restartCalls += 1
        let previous = runtime
        let source = runtime.pendingSource ?? runtime.activeSource
        runtime = CameraRuntimeSnapshot(state: source == nil ? .off : .active, activeSource: source)
        return mutation(.restartRuntime, previous: previous, current: runtime, access: access)
    }

    func release(access: DeviceSessionAccess) async -> CameraMutationResult {
        if blockRelease {
            blockRelease = false
            let waiters = releaseStartWaiters
            releaseStartWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            await withCheckedContinuation { continuation in blockedRelease = continuation }
        }
        let previous = runtime
        let source = runtime.activeSource ?? runtime.pendingSource
        runtime = CameraRuntimeSnapshot(state: source == nil ? .off : .pending, pendingSource: source)
        return mutation(.releaseRuntime, previous: previous, current: runtime, access: access)
    }

    func health(access: DeviceSessionAccess) async -> CameraRuntimeHealthResult {
        healthCalls += 1
        if blockHealth {
            blockHealth = false
            let waiters = healthStartWaiters
            healthStartWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            await withCheckedContinuation { continuation in blockedHealth = continuation }
        }
        let result = CameraRuntimeHealthResult(
            deviceID: access.deviceID,
            sessionID: access.sessionID,
            generation: access.generation,
            healthy: runtime.state != .failed,
            runtime: runtime,
        )
        if blockHealthAfterRead {
            blockHealthAfterRead = false
            let waiters = healthStartWaiters
            healthStartWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            await withCheckedContinuation { continuation in blockedHealth = continuation }
        }
        return result
    }

    func confirm(access: DeviceSessionAccess) -> CameraActivationConfirmationResult {
        if runtime.state == .pending, let source = runtime.pendingSource {
            runtime = CameraRuntimeSnapshot(
                state: .active,
                activeSource: source,
                applicationID: runtime.applicationID,
            )
        }
        return CameraActivationConfirmationResult(
            deviceID: access.deviceID,
            sessionID: access.sessionID,
            generation: access.generation,
            confirmed: runtime.state == .active,
            runtime: runtime,
        )
    }

    /// The producer stops on its own (a Mac camera unplugged): only a read sees it.
    func failProducer() {
        runtime = CameraRuntimeSnapshot(
            state: .failed,
            activeSource: runtime.activeSource,
            applicationID: runtime.applicationID,
        )
    }

    func clearCallCount() -> Int { clearCalls }
    func restartCallCount() -> Int { restartCalls }
    func runtimeSnapshot() -> CameraRuntimeSnapshot { runtime }

    private func mutation(
        _ operation: CameraMutationOperation,
        previous: CameraRuntimeSnapshot,
        current: CameraRuntimeSnapshot,
        access: DeviceSessionAccess,
    ) -> CameraMutationResult {
        CameraMutationResult(
            deviceID: access.deviceID,
            sessionID: access.sessionID,
            generation: access.generation,
            report: CameraTransactionReport(
                operation: operation,
                disposition: .committed,
                previous: previous,
                current: current,
            ),
        )
    }
}
