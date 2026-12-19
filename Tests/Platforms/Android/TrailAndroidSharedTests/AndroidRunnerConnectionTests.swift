import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport

@testable import TrailAndroidShared

@Suite("Android Runner connection")
struct AndroidRunnerConnectionTests {
    @Test("Journal entries use the host clock and keep their start when the final timing arrives")
    func speechTimebase() throws {
        var timebase = AndroidRunnerJournalTimebase()
        let first = try timebase.map(
            journal(now: 5_000, start: 4_900),
            at: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let update = try timebase.map(
            journal(now: 5_400, start: 4_900, playback: 5_010, end: 5_200),
            at: Date(timeIntervalSince1970: 1_700_000_000.420)
        )
        #expect(first.entries.first?.timeMs == 1_699_999_999_900)
        #expect(first.entries.first?.endTimeMs == nil)
        #expect(update.entries.first?.timeMs == first.entries.first?.timeMs)
        #expect(first.entries.first?.startTimeMs == nil)
        #expect(update.entries.first?.startTimeMs == 1_700_000_000_010)
        #expect(update.entries.first?.endTimeMs == 1_700_000_000_200)
    }

    @Test("An announcement after the device clock changes uses a fresh host time sample")
    func announcementTimebase() throws {
        var timebase = AndroidRunnerJournalTimebase()
        _ = try timebase.map(journal(now: 500, start: 200), at: Date(timeIntervalSince1970: 1_700_000_000))
        let result = try timebase.map(
            journal(now: 1_000, start: 1_000, mark: 2, kind: "announcement"),
            at: Date(timeIntervalSince1970: 1_700_000_002)
        )
        #expect(result.entries.first?.timeMs == 1_700_000_002_000)
    }

    @Test("Invalid Runner clock readings are refused before conversion", arguments: [
        (Int64.min, 0, 0), (Int64.max, 0, 0), (500, -1, 0),
        (500, 501, 501), (500, 200, 199), (500, 200, Int64.max)
    ] as [(Int64, Int64, Int64)])
    func invalidSpeechTime(now: Int64, start: Int64, end: Int64) {
        var timebase = AndroidRunnerJournalTimebase()
        #expect(throws: AndroidRunnerPrivateProtocolError.malformedFrame) {
            try timebase.map(
                journal(now: now, start: start, end: end),
                at: Date(timeIntervalSince1970: 1_700_000_000)
            )
        }
    }

    @Test("Playback fits between the request and the end", arguments: [Int64.min, 199, 401, Int64.max])
    func invalidPlaybackStart(_ playback: Int64) {
        var timebase = AndroidRunnerJournalTimebase()
        #expect(throws: AndroidRunnerPrivateProtocolError.malformedFrame) {
            try timebase.map(
                journal(now: 500, start: 200, playback: playback, end: 400),
                at: Date(timeIntervalSince1970: 1_700_000_000)
            )
        }
    }

    private func journal(
        now: Int64, start: Int64, playback: Int64? = nil, end: Int64? = nil,
        mark: UInt64 = 1, kind: String = "utterance"
    ) -> AndroidRunnerJournalBatch {
        AndroidRunnerJournalBatch(
            runnerInstanceID: "runner-1", elapsedRealtimeMs: now,
            entries: [.init(
                mark: mark, kind: kind, text: "Save", timeMs: start,
                group: nil, priority: nil, packageName: nil,
                interrupted: end == nil ? nil : false, startTimeMs: playback, endTimeMs: end
            )],
            next: mark, focus: nil
        )
    }

    @Test("Open authenticates, performs a functional ping, and shuts down once")
    func lifecycle() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture()
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )

        #expect(await fixture.responder.pingCount == 1)
        // The host proves it holds the secret before the Runner serves it (S-1).
        #expect(
            await fixture.responder.acceptedProof == (try AndroidRunnerPrivateProtocol.acceptedProof(
                runnerChallenge: "Y2hhbGxlbmdlLWJ5dGVzLTAxMjM0NTY3ODlhYmNkZWY=",
                runnerInstanceID: "runner-instance-1",
                nonce: "nonce-1",
                secret: fixture.secret,
            )),
        )
        async let first = connection.shutdown()
        async let second = connection.shutdown()
        let reports = await [first, second]

        #expect(reports.map(\.resourceAbsenceProven) == [true, true])
        #expect(reports.map(\.failures.isEmpty) == [true, true])
        #expect(await fixture.responder.shutdownCount == 1)
        #expect(await fixture.socket.closeCount == 1)
        #expect(await fixture.forward.closeCount == 1)
    }

    @Test("A bad handshake secret fails closed and removes the forward")
    func rejectsBadSecret() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(
            handshakeSecret: Data(repeating: 0x22, count: 32),
            suppliedSecret: Data(repeating: 0x11, count: 32),
        )

        do {
            _ = try await AndroidRunnerConnection.open(
                transport: fixture.transport,
                expectation: fixture.expectation,
                secret: fixture.secret,
                clock: clock,
            )
            Issue.record("Expected authentication to fail")
        } catch let failure as SessionSetupFailure {
            #expect(failure.error.code == .unauthenticated)
            #expect(failure.resourceAbsenceProven)
        }

        #expect(await fixture.socket.closeCount == 1)
        #expect(await fixture.forward.closeCount == 1)
    }

    @Test("A mismatched Runner instance in pong never becomes ready")
    func rejectsMismatchedRunnerInstance() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(responseRunnerInstanceID: "other-runner")

        do {
            _ = try await AndroidRunnerConnection.open(
                transport: fixture.transport,
                expectation: fixture.expectation,
                secret: fixture.secret,
                clock: clock,
            )
            Issue.record("Expected the instance fence to fail")
        } catch let failure as SessionSetupFailure {
            #expect(failure.error.code == .runnerIncompatible)
            #expect(failure.resourceAbsenceProven)
        }

        #expect(await fixture.socket.closeCount == 1)
        #expect(await fixture.forward.closeCount == 1)
    }

    @Test("A ping timeout poisons the connection without retrying the request", .timeLimit(.minutes(1)))
    func pingTimeoutClosesTransportWithoutRetry() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(maximumPingResponses: 1)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )

        let ping = Task { try await connection.ping() }
        await fixture.responder.waitForPingCount(2)
        // The exchange bound and the caller's timer both wait on the clock.
        await clock.waitForPendingSleeps(2)
        clock.advance(by: 5_000_000_000)
        do {
            try await ping.value
            Issue.record("Expected the second ping to time out")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
        }

        #expect(await fixture.responder.pingCount == 2)
        #expect(await fixture.socket.closeCount == 1)
        #expect(await fixture.forward.closeCount == 1)
    }

    @Test("Cancelling an admitted ping closes the generation without retry")
    func pingCancellationClosesTransport() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(maximumPingResponses: 1)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )

        let ping = Task { try await connection.ping() }
        await fixture.responder.waitForPingCount(2)
        ping.cancel()
        do {
            try await ping.value
            Issue.record("Expected the ping to be cancelled")
        } catch let error as TrailError {
            #expect(error.code == .cancelled)
        }

        #expect(await fixture.responder.pingCount == 2)
        #expect(await fixture.socket.closeCount == 1)
        #expect(await fixture.forward.closeCount == 1)
    }

    @Test("Geometry and Perception share one warm Runner and serialize complete exchanges")
    func outputDispatchIsSerial() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(blockScreenResponse: true)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )
        let request = try PerceptionRequest(applicationID: "app.vivaz.sample")

        let screenTask = Task { try await connection.screenGeometry() }
        await fixture.responder.waitForScreenCount(1)
        let perceptionTask = Task { try await connection.capturePerception(request) }

        // The screen response intentionally remains withheld. If complete exchanges were not
        // serialized, the perception request would reach the responder before it is released.
        for _ in 0 ..< 8 {
            await Task.yield()
        }
        #expect(await fixture.responder.perceptionCount == 0)

        await fixture.responder.releaseScreenResponse()
        let screen = try await screenTask.value
        let perception = try await perceptionTask.value

        let expectedPixelSize = try ScreenPixelSize(width: 200, height: 400)
        #expect(screen.pixelSize == expectedPixelSize)
        #expect(perception.applicationID == request.applicationID)
        #expect(perception.nodes.map(\.index) == [0, 1])
        #expect(await fixture.responder.screenCount == 1)
        #expect(await fixture.responder.perceptionCount == 1)
        #expect(await fixture.responder.maximumConcurrentOutputResponses == 1)
    }

    @Test("Accessibility and Clipboard share the existing authenticated request gate")
    func toolsDispatchSharesRequestGate() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(blockScreenResponse: true)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )

        let screenTask = Task { try await connection.screenGeometry() }
        await fixture.responder.waitForScreenCount(1)
        let treeTask = Task {
            try await connection.captureAccessibilityTree(
                maximumNodeCount: 3000,
                maximumDepth: 60,
            )
        }
        let clipboardTask = Task { try await connection.readClipboard() }

        for _ in 0 ..< 8 {
            await Task.yield()
        }
        #expect(await fixture.responder.accessibilityTreeCount == 0)
        #expect(await fixture.responder.clipboardReadCount == 0)

        await fixture.responder.releaseScreenResponse()
        _ = try await screenTask.value
        let tree = try await treeTask.value
        let clipboard = try await clipboardTask.value

        #expect(tree.nodes.map(\.index) == [0, 1])
        #expect(clipboard == "Runner clipboard 👋")
        #expect(await fixture.responder.accessibilityTreeCount == 1)
        #expect(await fixture.responder.clipboardReadCount == 1)

        let hit = try await connection.hitTestAccessibility(
            at: NormalizedPoint(x: 0.5, y: 0.5),
            maximumNodeCount: 3000,
            maximumDepth: 60,
        )
        #expect(try await connection.supportsClipboardTools())
        #expect(try await connection.supportsClipboardWrite())
        let byteCount = try await connection.writeClipboard("novo valor")
        #expect(hit.node?.label == "Continue")
        #expect(byteCount == "novo valor".utf8.count)
        #expect(await fixture.responder.accessibilityHitTestCount == 1)
        #expect(await fixture.responder.clipboardSupportCount == 1)
        #expect(await fixture.responder.clipboardWriteCount == 1)
    }

    @Test("Input returns a fenced acknowledgement and preserves the warm channel")
    func inputAcknowledgement() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture()
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )
        let request = try Self.homeRequest()

        let result = try await connection.performInput(request)
        try await connection.ping()

        #expect(result.resolution == nil)
        #expect(result.resolutionNanoseconds == 0)
        #expect(result.dispatchNanoseconds == 42)
        #expect(await fixture.responder.actionCount == 1)
        #expect(await fixture.responder.pingCount == 2)
        #expect(await fixture.socket.closeCount == 0)
    }

    @Test("Interactive pointer phases are acknowledged in order on the warm channel")
    func interactivePointerAcknowledgements() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture()
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )
        let gestureID = "gesture-1"
        let events = try [
            InteractivePointerEvent(
                gestureID: gestureID,
                sequence: 1,
                phase: .began,
                point: NormalizedPoint(x: 0.25, y: 0.30),
            ),
            InteractivePointerEvent(
                gestureID: gestureID,
                sequence: 2,
                phase: .moved,
                point: NormalizedPoint(x: 0.50, y: 0.55),
            ),
            InteractivePointerEvent(
                gestureID: gestureID,
                sequence: 3,
                phase: .ended,
                point: NormalizedPoint(x: 0.75, y: 0.80),
            ),
        ]

        for event in events {
            try await connection.performInteractivePointer(event)
        }
        try await connection.ping()

        #expect(await fixture.responder.pointerCount == 3)
        #expect(await fixture.responder.pingCount == 2)
        #expect(await fixture.socket.closeCount == 0)
    }

    @Test("Physical Back sends one Runner mutation and preserves the warm channel")
    func physicalBackDispatchesExactlyOnce() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture()
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )

        let result = try await connection.performInput(Self.backRequest())
        try await connection.ping()

        #expect(result.resolution == nil)
        #expect(await fixture.responder.actionCount == 1)
        #expect(await fixture.responder.pingCount == 2)
        #expect(await fixture.socket.closeCount == 0)
    }

    @Test("An authenticated semantic rejection preserves the warm channel")
    func semanticInputRejectionPreservesChannel() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(actionResponse: .semanticTargetNotFound)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )

        do {
            _ = try await connection.performInput(Self.elementTapRequest())
            Issue.record("Expected the semantic action rejection.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotFound)
        }
        try await connection.ping()

        #expect(await fixture.responder.actionCount == 1)
        #expect(await fixture.responder.pingCount == 2)
        #expect(await fixture.socket.closeCount == 0)
    }

    @Test("Authenticated application-context drift preserves the warm channel")
    func applicationContextDriftPreservesChannel() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(actionResponse: .semanticApplicationContextChanged)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )

        do {
            _ = try await connection.performInput(Self.elementTapRequest())
            Issue.record("Expected the application-context fence rejection.")
        } catch let error as TrailError {
            #expect(error.code == .applicationContextChanged)
        }
        try await connection.ping()

        #expect(await fixture.responder.actionCount == 1)
        #expect(await fixture.responder.pingCount == 2)
        #expect(await fixture.socket.closeCount == 0)
    }

    @Test("An authenticated pre-mutation timeout preserves the warm channel")
    func preMutationInputTimeoutPreservesChannel() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(actionResponse: .semanticTimeout)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )

        do {
            _ = try await connection.performInput(Self.homeRequest())
            Issue.record("Expected the authenticated pre-mutation timeout.")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
            #expect(error.retryable)
            #expect(error.details.contains(
                .init(key: "origin", value: "authenticated-android-runner"),
            ))
        }
        try await connection.ping()

        #expect(await fixture.responder.actionCount == 1)
        #expect(await fixture.responder.pingCount == 2)
        #expect(await fixture.socket.closeCount == 0)
    }

    @Test("A lost action acknowledgement becomes unknown and closes without retry", .timeLimit(.minutes(1)))
    func lostInputAcknowledgementClosesWithoutRetry() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(actionResponse: .none)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )
        let request = try Self.homeRequest()

        let action = Task { try await connection.performInput(request) }
        await fixture.responder.waitForActionCount(1)
        await clock.waitForPendingSleeps(1)
        // The default 5 s response timeout plus the 2 s home allowance.
        clock.advance(by: 7_000_000_000)
        do {
            _ = try await action.value
            Issue.record("Expected the action outcome to become unknown.")
        } catch let error as TrailError {
            #expect(error.code == .actionOutcomeUnknown)
            #expect(error.details.contains(.init(key: "actionId", value: request.actionID)))
        }
        do {
            try await connection.ping()
            Issue.record("Expected the uncertain generation to remain fenced.")
        } catch let error as TrailError {
            #expect(error.code == .runnerUnavailable)
        }
        let shutdown = await connection.shutdown()

        #expect(shutdown.resourceAbsenceProven)
        #expect(shutdown.failures.isEmpty)
        #expect(await fixture.responder.actionCount == 1)
        #expect(await fixture.socket.closeCount == 1)
        #expect(await fixture.forward.closeCount == 1)
    }

    @Test("A Runner that is already gone does not fail the shutdown that frees its resources")
    func shutdownOfALostRunnerProvesAbsence() async throws {
        // Regression test: a killed Runner made every device stop fail with
        // `runner_unavailable` ("could not prove resource absence"), one
        // `android-runner-private-channel` failure per lost Session.
        let fixture = try Self.makeFixture()
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: FakeRuntimeClock(),
        )
        try await fixture.socket.close()

        let shutdown = await connection.shutdown()

        #expect(shutdown.resourceAbsenceProven)
        #expect(shutdown.failures.isEmpty)
        #expect(await fixture.responder.shutdownCount == 0)
        #expect(await fixture.forward.closeCount == 1)
    }

    @Test("An uncertain action fences queued mutations before the gate releases", .timeLimit(.minutes(1)))
    func uncertainInputRejectsQueuedMutationBeforeDispatch() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(actionResponse: .none)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )
        let firstRequest = try Self.homeRequest()
        // Its own deadline (5 s + 12 s) outlasts the first action's (5 s + 2 s), so the queued
        // one ends by the fence, not by its own timeout.
        let queuedRequest = try Self.longPressRequest(durationMilliseconds: 10_000)

        let first = Task { try await connection.performInput(firstRequest) }
        await fixture.responder.waitForActionCount(1)
        let queued = Task { try await connection.performInput(queuedRequest) }
        await clock.waitForPendingSleeps(2)
        clock.advance(by: 7_000_000_000)

        do {
            _ = try await first.value
            Issue.record("Expected the first action outcome to become unknown.")
        } catch let error as TrailError {
            #expect(error.code == .actionOutcomeUnknown)
        }
        do {
            _ = try await queued.value
            Issue.record("Expected the queued action to be fenced before dispatch.")
        } catch let error as TrailError {
            #expect(error.code == .runnerUnavailable)
        }

        #expect(await fixture.responder.actionCount == 1)
        #expect(await fixture.socket.closeCount == 1)
    }

    @Test("Action-aware deadlines cover long presses and text dispatch", .timeLimit(.minutes(1)))
    func actionAwareDeadlines() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(actionResponse: .blocked)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )

        // Each acknowledgement arrives after the plain response timeout (5 s) has elapsed, inside
        // the longer deadline its action earns.
        let longPressRequest = try Self.longPressRequest(durationMilliseconds: 250)
        let longPress = Task { try await connection.performInput(longPressRequest) }
        await fixture.responder.waitForActionCount(1)
        await clock.waitForPendingSleeps(1)
        clock.advance(by: 6_000_000_000)
        await fixture.responder.releaseActionResponse()
        _ = try await longPress.value

        let typeRequest = PlatformInputActionRequest(
            actionID: "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
            action: .physical(.typeFocused(text: "Trail input")),
        )
        let typing = Task { try await connection.performInput(typeRequest) }
        await fixture.responder.waitForActionCount(2)
        await clock.waitForPendingSleeps(1)
        clock.advance(by: 6_000_000_000)
        await fixture.responder.releaseActionResponse()
        _ = try await typing.value
        try await connection.ping()

        #expect(await fixture.responder.actionCount == 2)
        #expect(await fixture.responder.pingCount == 2)
        #expect(await fixture.socket.closeCount == 0)
    }

    @Test("A stable-only element target fails before dispatch and keeps the channel warm")
    func stableOnlyTargetFailsBeforeDispatch() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture()
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )
        let stableTarget = try ElementTarget(stableID: "stable-" + String(repeating: "a", count: 64))
        let request = PlatformInputActionRequest(
            actionID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            action: .element(.tap(applicationID: "app.vivaz.sample", target: stableTarget)),
        )

        do {
            _ = try await connection.performInput(request)
            Issue.record("Expected stable-only dispatch to fail on the host.")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
        }
        try await connection.ping()

        #expect(await fixture.responder.actionCount == 0)
        #expect(await fixture.responder.pingCount == 2)
        #expect(await fixture.socket.closeCount == 0)
    }

    @Test("Cancelling queued input stays pre-dispatch and preserves the generation")
    func queuedInputCancellationPreservesGeneration() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(blockScreenResponse: true)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )

        let screen = Task { try await connection.screenGeometry() }
        await fixture.responder.waitForScreenCount(1)
        let input = Task { try await connection.performInput(Self.homeRequest()) }
        for _ in 0 ..< 10 {
            await Task.yield()
        }
        input.cancel()

        do {
            _ = try await input.value
            Issue.record("Expected queued Input cancellation.")
        } catch let error as TrailError {
            #expect(error.code == .cancelled)
        }
        await fixture.responder.releaseScreenResponse()
        _ = try await screen.value
        try await connection.ping()

        #expect(await fixture.responder.actionCount == 0)
        #expect(await fixture.responder.pingCount == 2)
        #expect(await fixture.socket.closeCount == 0)
    }

    @Test(
        "A read that outlives its deadline is abandoned and drained, never killing the Runner",
        .timeLimit(.minutes(1)),
    )
    func slowReadIsAbandonedAndDrained() async throws {
        // A production React Native app: a Perception read during a screen transition took ~8 s against a
        // 5 s deadline; closing the channel killed a healthy Runner and retired the generation.
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(blockScreenResponse: true)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )

        let stalled = Task { try await connection.screenGeometry() }
        await fixture.responder.waitForScreenCount(1)
        // The drain bound and the caller's timer both wait on the clock.
        await clock.waitForPendingSleeps(2)
        clock.advance(by: 5_000_000_000)
        do {
            _ = try await stalled.value
            Issue.record("Expected the stalled read to be abandoned.")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
            #expect(error.isAbandonedRunnerRead)
            #expect(error.sparesSession)
        }
        #expect(await fixture.socket.closeCount == 0)

        // The Runner answers late: the drain consumes that answer, then the next read runs on the
        // same channel and gets its own answer.
        await fixture.responder.releaseScreenResponse()
        let request = try PerceptionRequest(applicationID: "app.vivaz.sample")
        let perception = try await connection.capturePerception(request)

        #expect(perception.applicationID == request.applicationID)
        #expect(await fixture.responder.screenCount == 1)
        #expect(await fixture.responder.perceptionCount == 1)
        #expect(await fixture.socket.closeCount == 0)
        #expect(await fixture.forward.closeCount == 0)
    }

    @Test("A read queued behind a draining read is withdrawn before dispatch", .timeLimit(.minutes(1)))
    func readQueuedBehindDrainIsWithdrawn() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(blockScreenResponse: true)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )
        let request = try PerceptionRequest(applicationID: "app.vivaz.sample")

        let first = Task { try await connection.screenGeometry() }
        await fixture.responder.waitForScreenCount(1)
        await clock.waitForPendingSleeps(2)
        clock.advance(by: 5_000_000_000)
        await #expect(throws: TrailError.self) { _ = try await first.value }

        // Still draining (1 pending sleep); the queued read adds its timer. Its exchange bound
        // starts only at dispatch.
        let queued = Task { try await connection.capturePerception(request) }
        await clock.waitForPendingSleeps(2)
        clock.advance(by: 5_000_000_000)
        do {
            _ = try await queued.value
            Issue.record("Expected the queued read to be withdrawn.")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
            #expect(error.isAbandonedRunnerRead)
        }
        #expect(await fixture.responder.perceptionCount == 0)

        await fixture.responder.releaseScreenResponse()
        try await connection.ping()

        #expect(await fixture.responder.perceptionCount == 0)
        #expect(await fixture.socket.closeCount == 0)
    }

    @Test(
        "An action queued behind a slow read gets its whole deadline from dispatch",
        .timeLimit(.minutes(1)),
    )
    func actionQueuedBehindDrainKeepsItsDeadline() async throws {
        // A tap sent while a settle read drained a late answer was dispatched near the end of its
        // deadline and cut a moment later: the action became uncertain and the channel closed.
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(blockScreenResponse: true, actionResponse: .blocked)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )
        let start = clock.now()
        let second: UInt64 = 1_000_000_000

        let read = Task { try await connection.screenGeometry() }
        await fixture.responder.waitForScreenCount(1)
        await clock.waitForSleep(untilMonotonicNanoseconds: start + 5 * second)
        clock.advance(by: 5 * second)
        await #expect(throws: TrailError.self) { _ = try await read.value }

        // Home's deadline is 7 s; the action waits in the queue for 6.9 s of it.
        let action = Task { try await connection.performInput(Self.homeRequest()) }
        await clock.waitForSleep(untilMonotonicNanoseconds: start + 12 * second)
        clock.advance(by: 6_900_000_000)
        await fixture.responder.releaseScreenResponse()
        await fixture.responder.waitForActionCount(1)

        // The Runner answers 0.6 s after dispatch: past the deadline counted from the call, well
        // inside the one counted from dispatch.
        clock.advance(by: 600_000_000)
        await fixture.responder.releaseActionResponse()
        _ = try await action.value

        #expect(await fixture.socket.closeCount == 0)
        #expect(await fixture.forward.closeCount == 0)
    }

    @Test("A ping dispatched late and never answered still closes the channel", .timeLimit(.minutes(1)))
    func lateDispatchedPingStillTimesOut() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(maximumPingResponses: 1, blockScreenResponse: true)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )
        let start = clock.now()
        let second: UInt64 = 1_000_000_000

        let read = Task { try await connection.screenGeometry() }
        await fixture.responder.waitForScreenCount(1)
        await clock.waitForSleep(untilMonotonicNanoseconds: start + 5 * second)
        clock.advance(by: 5 * second)
        await #expect(throws: TrailError.self) { _ = try await read.value }

        let ping = Task { try await connection.ping() }
        await clock.waitForSleep(untilMonotonicNanoseconds: start + 10 * second)
        clock.advance(by: 4_900_000_000)
        await fixture.responder.releaseScreenResponse()
        await fixture.responder.waitForPingCount(2)

        clock.advance(by: 5 * second)
        do {
            try await ping.value
            Issue.record("Expected the unanswered ping to time out.")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
            #expect(!error.sparesSession)
        }
        #expect(await fixture.socket.closeCount == 1)
    }

    @Test("Cancelling a dispatched read abandons it without closing the Runner channel")
    func cancelledReadIsDrained() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(blockScreenResponse: true)
        let connection = try await AndroidRunnerConnection.open(
            transport: fixture.transport,
            expectation: fixture.expectation,
            secret: fixture.secret,
            clock: clock,
        )

        let screen = Task { try await connection.screenGeometry() }
        await fixture.responder.waitForScreenCount(1)
        screen.cancel()
        await #expect(throws: CancellationError.self) { _ = try await screen.value }

        await fixture.responder.releaseScreenResponse()
        try await connection.ping()
        #expect(await fixture.socket.closeCount == 0)
    }

    private struct Fixture {
        let expectation: AndroidRunnerHandshakeExpectation
        let secret: Data
        let responder: AndroidRunnerLifecycleResponder
        let socket: ScriptedAndroidRunnerSocket
        let forward: RecordingForwardController
        let transport: AndroidRunnerTransport
    }

    private static func makeFixture(
        handshakeSecret: Data = Data(repeating: 0x11, count: 32),
        suppliedSecret: Data? = nil,
        responseRunnerInstanceID: String = "runner-instance-1",
        maximumPingResponses: Int = .max,
        blockScreenResponse: Bool = false,
        actionResponse: AndroidRunnerActionTestResponse = .success,
    ) throws -> Fixture {
        let generation = try GenerationToken(
            daemonBootID: "daemon-boot-1",
            deviceID: DeviceID(
                namespace: .androidEmulator,
                nativeIdentifier: "Pixel_API_36",
            ),
            bootIdentity: "12345678-1234-4234-8234-123456789abc",
            ordinal: 1,
            sessionID: "session-1",
        )
        let expectation = try AndroidRunnerHandshakeExpectation(
            buildIdentity: "runner-build-1",
            artifactGeneration: "artifact-1",
            generationToken: generation,
            nonce: "nonce-1",
        )
        let claims = AndroidRunnerHandshakeClaims(
            product: AndroidRunnerHandshakeExpectation.product,
            platform: AndroidRunnerHandshakeExpectation.platform,
            protocolVersion: AndroidRunnerPrivateProtocol.version,
            buildIdentity: expectation.buildIdentity,
            artifactGeneration: expectation.artifactGeneration,
            daemonBootID: generation.daemonBootID,
            deviceID: generation.deviceID.rawValue,
            bootIdentity: generation.bootIdentity,
            sessionID: generation.sessionID,
            generationOrdinal: generation.ordinal,
            runnerInstanceID: "runner-instance-1",
            nonce: expectation.nonce,
            runnerChallenge: "Y2hhbGxlbmdlLWJ5dGVzLTAxMjM0NTY3ODlhYmNkZWY=",
        )
        let handshake = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.handshake,
                requestID: nil,
                payload: AndroidRunnerHandshakePayload(
                    claims: claims,
                    authentication: AndroidRunnerPrivateProtocol.authentication(
                        for: claims,
                        secret: handshakeSecret,
                    ),
                ),
            ),
        )
        let responder = AndroidRunnerLifecycleResponder(
            runnerInstanceID: responseRunnerInstanceID,
            maximumPingResponses: maximumPingResponses,
            blockScreenResponse: blockScreenResponse,
            actionResponse: actionResponse,
        )
        let socket = try ScriptedAndroidRunnerSocket(
            initialInbound: [AndroidRunnerPrivateProtocol.frame(body: handshake)],
            writeObserver: { frame in
                try await responder.respond(to: frame)
            },
        )
        let forward = RecordingForwardController()
        let transport = AndroidRunnerTransport(
            socket: socket,
            forwardController: forward,
            forwardLease: AndroidRunnerForwardLease(
                serial: "emulator-5554",
                localPort: 43127,
                guestPort: 38181,
            ),
            teardownTimeoutNanoseconds: 1_000_000_000,
        )
        return Fixture(
            expectation: expectation,
            secret: suppliedSecret ?? handshakeSecret,
            responder: responder,
            socket: socket,
            forward: forward,
            transport: transport,
        )
    }

    private static func homeRequest() throws -> PlatformInputActionRequest {
        PlatformInputActionRequest(
            actionID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            action: .physical(.home),
        )
    }

    private static func backRequest() -> PlatformInputActionRequest {
        PlatformInputActionRequest(
            actionID: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee",
            action: .physical(.back(bestEffort: false)),
        )
    }

    private static func elementTapRequest() throws -> PlatformInputActionRequest {
        try PlatformInputActionRequest(
            actionID: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
            action: .element(.tap(
                applicationID: "app.vivaz.sample",
                target: ElementTarget(accessibilityIdentifier: "missing"),
            )),
        )
    }

    private static func longPressRequest(
        durationMilliseconds: UInt64,
    ) throws -> PlatformInputActionRequest {
        try PlatformInputActionRequest(
            actionID: "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
            action: .physical(.longPress(
                point: NormalizedPoint(x: 0.5, y: 0.5),
                duration: InputDuration(milliseconds: durationMilliseconds),
            )),
        )
    }
}

enum AndroidRunnerActionTestResponse: Sendable {
    case success
    case semanticTargetNotFound
    case semanticApplicationContextChanged
    case semanticTimeout
    /// The Runner holds the acknowledgement until `releaseActionResponse()`.
    case blocked
    case none
}

private struct AndroidRunnerEnvelopeProbe: Decodable {
    let type: String
    let requestID: String?
}

actor AndroidRunnerLifecycleResponder {
    private let runnerInstanceID: String
    private let maximumPingResponses: Int
    private let blockScreenResponse: Bool
    private let actionResponse: AndroidRunnerActionTestResponse
    private(set) var acceptedProof: String?
    private(set) var pingCount = 0
    private(set) var shutdownCount = 0
    private(set) var screenCount = 0
    private(set) var perceptionCount = 0
    private(set) var accessibilityTreeCount = 0
    private(set) var accessibilityHitTestCount = 0
    private(set) var clipboardSupportCount = 0
    private(set) var clipboardReadCount = 0
    private(set) var clipboardWriteCount = 0
    private(set) var actionCount = 0
    private(set) var pointerCount = 0
    private(set) var maximumConcurrentOutputResponses = 0

    private var activeOutputResponses = 0
    private var screenCountWaiters: [CheckedContinuation<Void, Never>] = []
    private var screenRelease: CheckedContinuation<Void, Never>?
    private var actionRelease: CheckedContinuation<Void, Never>?

    init(
        runnerInstanceID: String,
        maximumPingResponses: Int,
        blockScreenResponse: Bool = false,
        actionResponse: AndroidRunnerActionTestResponse = .success,
    ) {
        self.runnerInstanceID = runnerInstanceID
        self.maximumPingResponses = maximumPingResponses
        self.blockScreenResponse = blockScreenResponse
        self.actionResponse = actionResponse
    }

    func respond(to frame: Data) async throws -> [Data] {
        guard frame.count >= MemoryLayout<UInt32>.size else {
            throw AndroidRunnerPrivateProtocolError.malformedFrame
        }
        let header = Data(frame.prefix(MemoryLayout<UInt32>.size))
        let length = try AndroidRunnerPrivateProtocol.decodeFrameLength(header)
        let body = Data(frame.dropFirst(MemoryLayout<UInt32>.size))
        guard body.count == length else {
            throw AndroidRunnerPrivateProtocolError.malformedFrame
        }
        let probe = try JSONDecoder().decode(AndroidRunnerEnvelopeProbe.self, from: body)
        switch probe.type {
        case AndroidRunnerMessageType.accepted:
            acceptedProof = try JSONDecoder().decode(
                AndroidRunnerEnvelope<AndroidRunnerAcceptedPayload>.self,
                from: body,
            ).payload.proof
            return []
        case AndroidRunnerMessageType.ping:
            pingCount += 1
            guard pingCount <= maximumPingResponses else { return [] }
            let requestID = try #require(probe.requestID)
            return try [framedInstanceResponse(
                type: AndroidRunnerMessageType.pong,
                requestID: requestID,
            )]
        case AndroidRunnerMessageType.shutdown:
            shutdownCount += 1
            let requestID = try #require(probe.requestID)
            return try [framedInstanceResponse(
                type: AndroidRunnerMessageType.closing,
                requestID: requestID,
            )]
        case AndroidRunnerMessageType.screenGet:
            screenCount += 1
            resumeScreenCountWaiters()
            activeOutputResponses += 1
            maximumConcurrentOutputResponses = max(
                maximumConcurrentOutputResponses,
                activeOutputResponses,
            )
            if blockScreenResponse {
                await withCheckedContinuation { continuation in
                    screenRelease = continuation
                }
            }
            activeOutputResponses -= 1
            let requestID = try #require(probe.requestID)
            return try [framedScreenResponse(requestID: requestID)]
        case AndroidRunnerMessageType.perceptionSnapshot:
            perceptionCount += 1
            activeOutputResponses += 1
            maximumConcurrentOutputResponses = max(
                maximumConcurrentOutputResponses,
                activeOutputResponses,
            )
            defer { activeOutputResponses -= 1 }
            let requestID = try #require(probe.requestID)
            return try [framedPerceptionResponse(requestID: requestID)]
        case AndroidRunnerMessageType.accessibilityTree:
            accessibilityTreeCount += 1
            let requestID = try #require(probe.requestID)
            return try [framedAccessibilityTreeResponse(requestID: requestID)]
        case AndroidRunnerMessageType.accessibilityHitTest:
            accessibilityHitTestCount += 1
            let requestID = try #require(probe.requestID)
            return try [framedAccessibilityHitTestResponse(requestID: requestID)]
        case AndroidRunnerMessageType.clipboardSupport:
            clipboardSupportCount += 1
            let requestID = try #require(probe.requestID)
            return try [framedClipboardSupportResponse(requestID: requestID)]
        case AndroidRunnerMessageType.clipboardRead:
            clipboardReadCount += 1
            let requestID = try #require(probe.requestID)
            return try [framedClipboardReadResponse(requestID: requestID)]
        case AndroidRunnerMessageType.clipboardWrite:
            clipboardWriteCount += 1
            let requestID = try #require(probe.requestID)
            let envelope = try JSONDecoder().decode(
                AndroidRunnerEnvelope<AndroidRunnerClipboardWritePayload>.self,
                from: body,
            )
            let byteCount = try #require(Data(base64Encoded: envelope.payload.textBase64)).count
            return try [framedClipboardWriteResponse(
                requestID: requestID,
                byteCount: byteCount,
            )]
        case AndroidRunnerMessageType.actionPerform:
            actionCount += 1
            let requestID = try #require(probe.requestID)
            let envelope = try JSONDecoder().decode(
                AndroidRunnerEnvelope<AndroidRunnerActionRequestPayload>.self,
                from: body,
            )
            switch actionResponse {
            case .success:
                return try [framedActionResponse(
                    requestID: requestID,
                    request: envelope.payload,
                )]
            case .blocked:
                await withCheckedContinuation { continuation in
                    actionRelease = continuation
                }
                return try [framedActionResponse(
                    requestID: requestID,
                    request: envelope.payload,
                )]
            case .semanticTargetNotFound:
                return try [framedErrorResponse(
                    requestID: requestID,
                    code: "target_not_found",
                    message: "The requested element was not found.",
                )]
            case .semanticApplicationContextChanged:
                return try [framedErrorResponse(
                    requestID: requestID,
                    code: "application_context_changed",
                    message: "The foreground Android package changed before mutation.",
                )]
            case .semanticTimeout:
                return try [framedErrorResponse(
                    requestID: requestID,
                    code: "timeout",
                    message: "Target resolution timed out before mutation.",
                )]
            case .none:
                return []
            }
        case AndroidRunnerMessageType.pointerPerform:
            pointerCount += 1
            let requestID = try #require(probe.requestID)
            let envelope = try JSONDecoder().decode(
                AndroidRunnerEnvelope<AndroidRunnerPointerRequestPayload>.self,
                from: body,
            )
            return try [framedPointerResponse(
                requestID: requestID,
                request: envelope.payload,
            )]
        default:
            throw AndroidRunnerPrivateProtocolError.unexpectedMessage(
                expected: "Runner lifecycle or Output message",
                actual: probe.type,
            )
        }
    }

    func waitForPingCount(_ expected: Int) async {
        while pingCount < expected {
            await Task.yield()
        }
    }

    func waitForScreenCount(_ expected: Int) async {
        guard screenCount < expected else { return }
        await withCheckedContinuation { continuation in
            screenCountWaiters.append(continuation)
        }
    }

    func waitForActionCount(_ expected: Int) async {
        while actionCount < expected {
            await Task.yield()
        }
    }

    func releaseActionResponse() {
        actionRelease?.resume()
        actionRelease = nil
    }

    func releaseScreenResponse() {
        screenRelease?.resume()
        screenRelease = nil
    }

    private func framedInstanceResponse(type: String, requestID: String) throws -> Data {
        let body = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: type,
                requestID: requestID,
                payload: AndroidRunnerInstancePayload(runnerInstanceID: runnerInstanceID),
            ),
        )
        return try AndroidRunnerPrivateProtocol.frame(body: body)
    }

    private func framedScreenResponse(requestID: String) throws -> Data {
        let body = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.screen,
                requestID: requestID,
                payload: AndroidRunnerScreenPayload(
                    runnerInstanceID: runnerInstanceID,
                    geometry: outputGeometryPayload,
                ),
            ),
        )
        return try AndroidRunnerPrivateProtocol.frame(body: body)
    }

    private func framedPerceptionResponse(requestID: String) throws -> Data {
        let body = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.perceptionSnapshotResult,
                requestID: requestID,
                payload: AndroidRunnerPerceptionSnapshotPayload(
                    runnerInstanceID: runnerInstanceID,
                    applicationID: "app.vivaz.sample",
                    geometry: outputGeometryPayload,
                    nodes: [
                        AndroidRunnerPerceptionNodePayload(
                            index: 0,
                            parentIndex: nil,
                            role: PerceptionRole.application.rawValue,
                            platformRole: "Application",
                            accessibilityIdentifier: "output-root",
                            label: "Output",
                            title: nil,
                            value: nil,
                            placeholder: nil,
                            frameInScreenPoints: outputGeometryPayload.viewportInScreenPoints,
                            enabled: true,
                            focused: nil,
                            selected: nil,
                        ),
                        AndroidRunnerPerceptionNodePayload(
                            index: 1,
                            parentIndex: 0,
                            role: PerceptionRole.button.rawValue,
                            platformRole: "Button",
                            accessibilityIdentifier: "continue",
                            label: "Continue",
                            title: nil,
                            value: nil,
                            placeholder: nil,
                            frameInScreenPoints: AndroidRunnerScreenRectPayload(
                                x: 10,
                                y: 20,
                                width: 80,
                                height: 44,
                            ),
                            enabled: true,
                            focused: false,
                            selected: false,
                        ),
                    ],
                    truncated: false,
                    truncationReason: nil,
                ),
            ),
        )
        return try AndroidRunnerPrivateProtocol.frame(
            body: body,
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize,
        )
    }

    private func framedActionResponse(
        requestID: String,
        request: AndroidRunnerActionRequestPayload,
    ) throws -> Data {
        let resolution: AndroidRunnerActionResolutionPayload? = switch (request.scope, request.kind) {
        case (InputScope.physical.rawValue, InputActionKind.tap.rawValue),
             (InputScope.physical.rawValue, InputActionKind.doubleTap.rawValue),
             (InputScope.physical.rawValue, InputActionKind.longPress.rawValue):
            AndroidRunnerActionResolutionPayload(
                method: InputResolutionMethod.explicitPoint.rawValue,
                target: nil,
                point: request.point,
                endPoint: nil,
                frameInScreenPoints: nil,
                geometry: outputGeometryPayload,
            )
        case (InputScope.physical.rawValue, InputActionKind.swipe.rawValue),
             (InputScope.physical.rawValue, InputActionKind.drag.rawValue):
            AndroidRunnerActionResolutionPayload(
                method: InputResolutionMethod.explicitPoint.rawValue,
                target: nil,
                point: request.point,
                endPoint: request.endPoint,
                frameInScreenPoints: nil,
                geometry: outputGeometryPayload,
            )
        default:
            nil
        }
        let body = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.actionPerformed,
                requestID: requestID,
                payload: AndroidRunnerActionPerformedPayload(
                    runnerInstanceID: runnerInstanceID,
                    actionID: request.actionID,
                    scope: request.scope,
                    kind: request.kind,
                    resolution: resolution,
                    resolutionNanoseconds: 0,
                    dispatchNanoseconds: 42,
                    touches: nil,
                ),
            ),
        )
        return try AndroidRunnerPrivateProtocol.frame(body: body)
    }

    private func framedPointerResponse(
        requestID: String,
        request: AndroidRunnerPointerRequestPayload,
    ) throws -> Data {
        let body = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.pointerPerformed,
                requestID: requestID,
                payload: AndroidRunnerPointerPerformedPayload(
                    runnerInstanceID: runnerInstanceID,
                    gestureID: request.gestureID,
                    sequence: request.sequence,
                    phase: request.phase,
                ),
            ),
        )
        return try AndroidRunnerPrivateProtocol.frame(body: body)
    }

    private func framedAccessibilityTreeResponse(requestID: String) throws -> Data {
        let body = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.accessibilityTreeResult,
                requestID: requestID,
                payload: AndroidRunnerAccessibilityTreePayload(
                    runnerInstanceID: runnerInstanceID,
                    geometry: outputGeometryPayload,
                    nodes: accessibilityNodes,
                ),
            ),
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
        )
        return try AndroidRunnerPrivateProtocol.frame(
            body: body,
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
        )
    }

    private func framedAccessibilityHitTestResponse(requestID: String) throws -> Data {
        let body = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.accessibilityHitTestResult,
                requestID: requestID,
                payload: AndroidRunnerAccessibilityHitTestPayload(
                    runnerInstanceID: runnerInstanceID,
                    geometry: outputGeometryPayload,
                    node: accessibilityNodes[1],
                ),
            ),
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
        )
        return try AndroidRunnerPrivateProtocol.frame(
            body: body,
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
        )
    }

    private func framedClipboardReadResponse(requestID: String) throws -> Data {
        let body = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.clipboardReadResult,
                requestID: requestID,
                payload: AndroidRunnerClipboardReadPayload(
                    runnerInstanceID: runnerInstanceID,
                    textBase64: Data("Runner clipboard 👋".utf8).base64EncodedString(),
                ),
            ),
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
        )
        return try AndroidRunnerPrivateProtocol.frame(
            body: body,
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
        )
    }

    private func framedClipboardSupportResponse(requestID: String) throws -> Data {
        let body = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.clipboardSupportResult,
                requestID: requestID,
                payload: AndroidRunnerClipboardSupportPayload(
                    runnerInstanceID: runnerInstanceID,
                    read: true,
                    write: true,
                ),
            ),
        )
        return try AndroidRunnerPrivateProtocol.frame(body: body)
    }

    private func framedClipboardWriteResponse(
        requestID: String,
        byteCount: Int,
    ) throws -> Data {
        let body = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.clipboardWriteResult,
                requestID: requestID,
                payload: AndroidRunnerClipboardWriteResultPayload(
                    runnerInstanceID: runnerInstanceID,
                    byteCount: byteCount,
                ),
            ),
        )
        return try AndroidRunnerPrivateProtocol.frame(body: body)
    }

    private func framedErrorResponse(
        requestID: String,
        code: String,
        message: String,
    ) throws -> Data {
        let body = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.error,
                requestID: requestID,
                payload: AndroidRunnerErrorPayload(
                    runnerInstanceID: runnerInstanceID,
                    code: code,
                    message: message,
                ),
            ),
        )
        return try AndroidRunnerPrivateProtocol.frame(body: body)
    }

    private func resumeScreenCountWaiters() {
        let waiters = screenCountWaiters
        screenCountWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private var outputGeometryPayload: AndroidRunnerScreenGeometryPayload {
        AndroidRunnerScreenGeometryPayload(
            viewportInScreenPoints: AndroidRunnerScreenRectPayload(
                x: 0,
                y: 0,
                width: 100,
                height: 200,
            ),
            pixelSize: AndroidRunnerScreenPixelSizePayload(width: 200, height: 400),
            scale: 2,
            orientation: ScreenOrientation.portrait.rawValue,
            devicePhysicalOrientation: DevicePhysicalOrientation.portrait.rawValue,
        )
    }

    private var accessibilityNodes: [AndroidRunnerAccessibilityNodePayload] {
        [
            AndroidRunnerAccessibilityNodePayload(
                index: 0,
                parentIndex: nil,
                depth: 0,
                role: "window",
                subrole: nil,
                label: "Output",
                identifier: "output-root",
                value: nil,
                help: nil,
                placeholder: nil,
                roleDescription: nil,
                frameInScreenPoints: outputGeometryPayload.viewportInScreenPoints,
                enabled: true,
                focused: false,
                selected: false,
                traitsRaw: 0,
                secure: false,
            ),
            AndroidRunnerAccessibilityNodePayload(
                index: 1,
                parentIndex: 0,
                depth: 1,
                role: "button",
                subrole: nil,
                label: "Continue",
                identifier: "continue",
                value: nil,
                help: nil,
                placeholder: nil,
                roleDescription: nil,
                frameInScreenPoints: AndroidRunnerScreenRectPayload(
                    x: 10,
                    y: 20,
                    width: 80,
                    height: 44,
                ),
                enabled: true,
                focused: false,
                selected: false,
                traitsRaw: 0,
                secure: false,
            ),
        ]
    }
}
