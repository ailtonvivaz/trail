import Foundation
import Synchronization
import Testing
@testable import TrailRuntime

@Suite("D8 tolerant element search")
struct ElementTolerantSearchTests {
    @Test("Tolerant text is trimmed, NFC and case-insensitive; exact stays NFC only")
    func textMatching() {
        #expect(ElementTextMatching.exact("Café", "Cafe\u{301}"))
        #expect(!ElementTextMatching.exact("Continue", "continue"))
        #expect(ElementTextMatching.tolerant("  Continue \n", "continue"))
        #expect(ElementTextMatching.tolerant("CAFÉ", "cafe\u{301}"))
        #expect(!ElementTextMatching.tolerant("Continue", "   "))
        #expect(!ElementTextMatching.tolerant(nil, "x"))
        #expect(ElementTextMatching.match(["Go", "go"], "go") == .exact)
        #expect(ElementTextMatching.match([" GO "], "go") == .tolerant)
        #expect(ElementTextMatching.match(["Stop"], "go") == nil)
    }

    @Test("Exact match wins and is reported exact")
    func exactFirst() throws {
        let snapshot = try ElementWaitFixture.snapshot([
            .button(label: "Continue"),
            .button(label: "continue ", y: 60),
        ])
        let resolved = try ElementQueryResolver.resolve(ElementQuery(value: "Continue"), in: snapshot)
        #expect(resolved.element.label == "Continue")
        #expect(resolved.matchedBy == .exact)
    }

    @Test("A unique tolerant match is accepted and reported tolerant")
    func uniqueTolerant() throws {
        let snapshot = try ElementWaitFixture.snapshot([
            .button(label: "  Fazer Log-in "),
            .button(label: "Cancelar", y: 60),
        ])
        let resolved = try ElementQueryResolver.resolve(
            ElementQuery(value: "fazer log-in"),
            in: snapshot
        )
        #expect(resolved.element.label == "  Fazer Log-in ")
        #expect(resolved.matchedBy == .tolerant)
    }

    @Test("Several tolerant matches stay ambiguous, with matchedBy tolerant")
    func ambiguousTolerant() throws {
        let snapshot = try ElementWaitFixture.snapshot([
            .button(label: "OK "),
            .button(label: "ok", y: 60),
        ])
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(value: "Ok"), in: snapshot)
            Issue.record("Two loose matches must not resolve.")
        } catch let error as TrailError {
            #expect(error.code == .targetAmbiguous)
            #expect(error.details.contains { $0.key == "matchedBy" && $0.value == "tolerant" })
        }
        // An index cannot pick among loose matches.
        #expect(throws: TrailError.self) {
            try ElementQueryResolver.resolve(ElementQuery(value: "Ok", index: 1), in: snapshot)
        }
    }

    @Test("An explicit accessibility identifier is never matched loosely")
    func identifierStaysExact() throws {
        let snapshot = try ElementWaitFixture.snapshot([.button(identifier: "Submit", label: "Send")])
        do {
            _ = try ElementQueryResolver.resolve(
                ElementQuery(accessibilityIdentifier: "submit"),
                in: snapshot
            )
            Issue.record("Identifier must be exact.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotFound)
        }
    }

    @Test("Re-grounding retries only a tolerant, unique match, with the element's exact target")
    func regrounding() throws {
        let snapshot = try ElementWaitFixture.snapshot([.button(label: "Allow Once")])
        let request = try InputActionRequest(
            actionID: UUID().uuidString.lowercased(),
            action: .element(.tap(application: .identifier("app.fixture"), query: ElementQuery(value: "allow once")))
        )
        let retry = try #require(try TolerantElementRegrounding.retryRequest(
            for: request,
            applicationID: "app.fixture",
            in: snapshot
        ))
        guard case let .element(.tap(applicationID, target)) = retry.action else {
            Issue.record("Expected a tap.")
            return
        }
        #expect(applicationID == "app.fixture")
        #expect(target.label == "Allow Once")

        let exact = try InputActionRequest(
            actionID: UUID().uuidString.lowercased(),
            action: .element(.tap(application: .foreground, query: ElementQuery(value: "Allow Once")))
        )
        #expect(try TolerantElementRegrounding.retryRequest(
            for: exact,
            applicationID: "app.fixture",
            in: snapshot
        ) == nil)
        let absent = try InputActionRequest(
            actionID: UUID().uuidString.lowercased(),
            action: .element(.tap(application: .foreground, query: ElementQuery(value: "Deny")))
        )
        #expect(try TolerantElementRegrounding.retryRequest(
            for: absent,
            applicationID: "app.fixture",
            in: snapshot
        ) == nil)
    }
}

@Suite("D7 element wait")
struct ElementWaitTests {
    @Test("Conditions validate their text")
    func conditionValidation() throws {
        let query = try ElementQuery(value: "Total")
        #expect(throws: TrailError.self) { try ElementWaitCondition(query: query, until: .hasText) }
        #expect(throws: TrailError.self) {
            try ElementWaitCondition(query: query, until: .appears, text: "x")
        }
        _ = try ElementWaitCondition(query: query, until: .hasText, text: "R$ 10")
    }

    @Test("Element waits require a condition and can infer selection, while input cannot use element mode")
    func requestValidation() throws {
        let policy = try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 1_000)
        let condition = try ElementWaitCondition(query: ElementQuery(value: "Go"), until: .appears)
        _ = try SynchronizationWaitRequest(applicationID: "app.fixture", policy: policy, element: condition)
        #expect(throws: TrailError.self) {
            try SynchronizationWaitRequest(applicationID: "app.fixture", policy: policy)
        }
        let implicit = try SynchronizationWaitRequest(policy: policy, element: condition)
        #expect(implicit.applicationID == nil)
        #expect(implicit.element == condition)
        let settled = try InputCompletionPolicy(mode: .settled, applicationID: "app.fixture")
        #expect(throws: TrailError.self) {
            try SynchronizationWaitRequest(applicationID: "app.fixture", policy: settled, element: condition)
        }
        #expect(throws: TrailError.self) {
            try InputActionRequest(
                actionID: UUID().uuidString.lowercased(),
                action: .element(.tap(application: .foreground, query: ElementQuery(value: "Go"))),
                completion: InputCompletionPolicy(mode: .element, applicationID: "app.fixture")
            )
        }
    }

    @Test("Evaluator: each condition and the state it reports")
    func evaluator() throws {
        let onScreen = ElementWaitFixture.element(frame: try ScreenRect(x: 10, y: 10, width: 40, height: 20))
        let found = ElementSighting(
            selection: .found(onScreen, candidateCount: 1),
            matchedBy: .exact,
            onScreenCandidateCount: 1
        )
        let condition = { (until: ElementWaitUntil, text: String?) in
            try ElementWaitCondition(query: ElementQuery(value: "x"), until: until, text: text)
        }

        #expect(ElementWaitEvaluator.evaluate(found, condition: try condition(.appears, nil), previousFrame: nil).satisfied)
        let disappearing = ElementWaitEvaluator.evaluate(found, condition: try condition(.disappears, nil), previousFrame: nil)
        #expect(!disappearing.satisfied)
        #expect(disappearing.state == .present)

        let gone = ElementSighting(selection: .notFound, matchedBy: nil, onScreenCandidateCount: 0)
        #expect(ElementWaitEvaluator.evaluate(gone, condition: try condition(.disappears, nil), previousFrame: nil).satisfied)
        #expect(ElementWaitEvaluator.evaluate(gone, condition: try condition(.appears, nil), previousFrame: nil).state == .notFound)

        let offscreen = ElementSighting(
            selection: .found(ElementWaitFixture.element(frame: try ScreenRect(x: 0, y: 900, width: 40, height: 20), onScreen: false), candidateCount: 1),
            matchedBy: .exact,
            onScreenCandidateCount: 0
        )
        #expect(ElementWaitEvaluator.evaluate(offscreen, condition: try condition(.appears, nil), previousFrame: nil).state == .offscreen)
        #expect(ElementWaitEvaluator.evaluate(offscreen, condition: try condition(.disappears, nil), previousFrame: nil).satisfied)

        // A sliver on screen with its centre off it: present, but not actionable.
        let sliver = ElementSighting(
            selection: .found(ElementWaitElement(
                label: "Total: 3",
                role: .button,
                frameInScreenPoints: try ScreenRect(x: 10, y: -30, width: 40, height: 40),
                enabled: true,
                onScreen: true,
                activationPoint: nil
            ), candidateCount: 1),
            matchedBy: .exact,
            onScreenCandidateCount: 1
        )
        #expect(ElementWaitEvaluator.evaluate(sliver, condition: try condition(.actionable, nil), previousFrame: nil).state == .offscreen)
        #expect(ElementWaitEvaluator.evaluate(sliver, condition: try condition(.appears, nil), previousFrame: nil).satisfied)

        let moving = ElementWaitEvaluator.evaluate(found, condition: try condition(.actionable, nil), previousFrame: nil)
        #expect(moving.state == .moving)
        let stable = ElementWaitEvaluator.evaluate(
            found,
            condition: try condition(.actionable, nil),
            previousFrame: try ScreenRect(x: 11, y: 10, width: 40, height: 20)
        )
        #expect(stable.state == .actionable)
        #expect(stable.needsCoverage)
        let (covered, cause) = ElementWaitEvaluator.applying(.covered(cause: "Tab Bar"), to: stable)
        #expect(covered.state == .covered)
        #expect(!covered.satisfied)
        #expect(cause == "Tab Bar")

        let disabled = ElementSighting(
            selection: .found(ElementWaitFixture.element(frame: try ScreenRect(x: 10, y: 10, width: 40, height: 20), enabled: false), candidateCount: 1),
            matchedBy: .exact,
            onScreenCandidateCount: 1
        )
        #expect(ElementWaitEvaluator.evaluate(disabled, condition: try condition(.actionable, nil), previousFrame: nil).state == .disabled)

        let text = ElementWaitEvaluator.evaluate(found, condition: try condition(.hasText, " total: 3 "), previousFrame: nil)
        #expect(text.satisfied)
        #expect(text.textMatchedBy == .tolerant)
        #expect(ElementWaitEvaluator.evaluate(found, condition: try condition(.hasText, "Total: 4"), previousFrame: nil).state == .textMismatch)
    }

    @Test("The loop waits until the element appears, on the engine's clock")
    func appearsAfterReads() async throws {
        let condition = try ElementWaitCondition(query: ElementQuery(value: "Done"), until: .appears)
        let absent = try ElementWaitFixture.snapshot([.button(label: "Loading")])
        let present = try ElementWaitFixture.snapshot([.button(label: "Done")])
        let script = ElementSnapshotScript([absent, absent, present])
        let clock = ElementWaitClock()

        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 1_000, pollIntervalMilliseconds: 100),
            deadline: 1_000_000_000,
            clock: clock,
            read: {
                let snapshot = try await script.next()
                return .init(sighting: .perception(condition.query, in: snapshot), snapshot: snapshot)
            },
            probeCoverage: { _ in nil }
        )

        #expect(run.terminal == .satisfied)
        #expect(run.observationCount == 3)
        #expect(run.stateChanged)
        #expect(run.outcome?.state == .present)
        #expect(run.lastSnapshot?.elements.contains { $0.label == "Done" } == true)
    }

    @Test("A timeout reports the last state seen")
    func timeoutKeepsLastState() async throws {
        let condition = try ElementWaitCondition(query: ElementQuery(value: "Pay"), until: .actionable)
        let disabled = try ElementWaitFixture.snapshot([.button(label: "Pay", enabled: false)])
        let script = ElementSnapshotScript([disabled])
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 300, pollIntervalMilliseconds: 100),
            deadline: 300_000_000,
            clock: ElementWaitClock(),
            read: {
                let snapshot = try await script.next()
                return .init(sighting: .perception(condition.query, in: snapshot), snapshot: snapshot)
            },
            probeCoverage: { _ in nil }
        )
        #expect(run.terminal == .timedOut)
        #expect(run.outcome?.state == .disabled)
        #expect(run.outcome?.satisfied == false)
    }

    @Test("Ambiguity fails at once, like the tap")
    func ambiguityFailsFast() async throws {
        let condition = try ElementWaitCondition(query: ElementQuery(role: .button), until: .appears)
        let two = try ElementWaitFixture.snapshot([.button(label: "A"), .button(label: "B", y: 120)])
        let script = ElementSnapshotScript([two])
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 1_000),
            deadline: 1_000_000_000,
            clock: ElementWaitClock(),
            read: {
                let snapshot = try await script.next()
                return .init(sighting: .perception(condition.query, in: snapshot), snapshot: snapshot)
            },
            probeCoverage: { _ in nil }
        )
        #expect(run.terminal == .failed)
        #expect(run.failureCode == .targetAmbiguous)
        #expect(run.observationCount == 1)
        #expect(run.outcome?.state == .ambiguous)
        #expect(run.outcome?.candidateCount == 2)
    }

    @Test("Actionable needs two steady reads and a clear hit-test", arguments: [
        ElementCoverage.covered(cause: "Toast"), .unconfirmed,
    ])
    func actionableNeedsStabilityAndCoverage(initial: ElementCoverage) async throws {
        let condition = try ElementWaitCondition(query: ElementQuery(value: "Next"), until: .actionable)
        let sliding = try ElementWaitFixture.snapshot([.button(label: "Next", x: 60)])
        let settled = try ElementWaitFixture.snapshot([.button(label: "Next", x: 10)])
        let script = ElementSnapshotScript([sliding, settled, settled, settled])
        let probes = Mutex(0)
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 1_000, pollIntervalMilliseconds: 100),
            deadline: 1_000_000_000,
            clock: ElementWaitClock(),
            read: {
                let snapshot = try await script.next()
                return .init(sighting: .perception(condition.query, in: snapshot), snapshot: snapshot)
            },
            probeCoverage: { _ in
                // Only the second probe confirms the recipient.
                let count = probes.withLock { value -> Int in
                    value += 1
                    return value
                }
                return count == 1 ? initial : .clear
            }
        )
        #expect(run.terminal == .satisfied)
        #expect(run.outcome?.state == .actionable)
        // sliding → present (no previous read); settled → moving (it moved since); settled →
        // steady but unconfirmed; settled → actionable.
        #expect(run.observationCount == 4)
        #expect(probes.withLock { $0 } == 2)
    }

    @Test("A read that started in time and came back late still proves the element actionable")
    func lateReadCounts() async throws {
        let condition = try ElementWaitCondition(query: ElementQuery(value: "Next"), until: .actionable)
        let snapshot = try ElementWaitFixture.snapshot([.button(label: "Next")])
        let clock = ElementWaitClock()
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 1_000, pollIntervalMilliseconds: 100),
            deadline: 1_000_000_000,
            clock: clock,
            read: {
                // 0 → 600 ms, then 700 → 1 300 ms.
                try await clock.sleep(untilMonotonicNanoseconds: clock.now() + 600_000_000)
                return .init(sighting: .perception(condition.query, in: snapshot), snapshot: snapshot)
            },
            probeCoverage: { _ in .clear }
        )
        #expect(run.terminal == .satisfied)
        #expect(run.outcome?.state == .actionable)
        #expect(run.observationCount == 2)
    }

    @Test("An element read once before the deadline is present, not moving")
    func singleReadIsNotMovement() async throws {
        let condition = try ElementWaitCondition(query: ElementQuery(value: "Next"), until: .actionable)
        let snapshot = try ElementWaitFixture.snapshot([.button(label: "Next")])
        let clock = ElementWaitClock()
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 1_000, pollIntervalMilliseconds: 100),
            deadline: 1_000_000_000,
            clock: clock,
            read: {
                try await clock.sleep(untilMonotonicNanoseconds: clock.now() + 950_000_000)
                return .init(sighting: .perception(condition.query, in: snapshot), snapshot: snapshot)
            },
            probeCoverage: { _ in .clear }
        )
        #expect(run.terminal == .timedOut)
        #expect(run.outcome?.state == .present)
        #expect(run.observationCount == 1)
    }

    @Test("A gap in the reads breaks the proof of a steady frame", arguments: [
        TrailError(code: .observationStale, message: "Screen changed during the read."),
        TrailError(code: .runnerUnavailable, message: "Read interrupted.", retryable: true),
    ])
    func interruptedStability(error: TrailError) async throws {
        let condition = try ElementWaitCondition(query: ElementQuery(value: "Next"), until: .actionable)
        let snapshot = try ElementWaitFixture.snapshot([.button(label: "Next")])
        let clock = ElementWaitClock()
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 300, pollIntervalMilliseconds: 100),
            deadline: 300_000_000,
            clock: clock,
            read: {
                if clock.now() == 100_000_000 { throw error }
                return .init(sighting: .perception(condition.query, in: snapshot), snapshot: snapshot)
            },
            probeCoverage: { _ in .clear }
        )
        #expect(run.terminal == .timedOut)
        #expect(run.outcome?.state == .present)
        #expect(run.lastReadError == nil)
    }

    @Test("A read made stale by a concurrent mutation is read again, not a failure")
    func staleReadRetries() async throws {
        let condition = try ElementWaitCondition(query: ElementQuery(value: "Next"), until: .appears)
        let snapshot = try ElementWaitFixture.snapshot([.button(label: "Next")])
        let reads = Mutex(0)
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 1_000, pollIntervalMilliseconds: 100),
            deadline: 1_000_000_000,
            clock: ElementWaitClock(),
            read: {
                let count = reads.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    throw TrailError(
                        code: .observationStale,
                        message: "stale",
                        details: [.init(key: "reason", value: "mutation_started_during_capture")]
                    )
                }
                return .init(sighting: .perception(condition.query, in: snapshot), snapshot: snapshot)
            },
            probeCoverage: { _ in nil }
        )
        #expect(run.terminal == .satisfied)
        #expect(run.observationCount == 1)
        #expect(reads.withLock { $0 } == 2)
    }

    @Test("A failed read ends the wait as failed with its code")
    func failedRead() async throws {
        let condition = try ElementWaitCondition(query: ElementQuery(value: "x"), until: .appears)
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 1_000),
            deadline: 1_000_000_000,
            clock: ElementWaitClock(),
            read: { throw TrailError(code: .applicationNotForeground, message: "gone") },
            probeCoverage: { _ in nil }
        )
        #expect(run.terminal == .failed)
        #expect(run.failureCode == .applicationNotForeground)
        #expect(run.outcome == nil)
    }

    private static let staleRootError = TrailError(
        code: .capabilityUnavailable,
        message: "The iOS Simulator's accessibility tree stays stale, so the screen cannot be read.",
        retryable: true
    )

    @Test("A retryable read failure does not end the wait: the element appears after it")
    func transientFailureThenPresent() async throws {
        let condition = try ElementWaitCondition(query: ElementQuery(value: "Done"), until: .appears)
        let present = try ElementWaitFixture.snapshot([.button(label: "Done")])
        let failures = Mutex(3)
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 1_000, pollIntervalMilliseconds: 100),
            deadline: 1_000_000_000,
            clock: ElementWaitClock(),
            read: {
                let fail = failures.withLock { remaining -> Bool in
                    guard remaining > 0 else { return false }
                    remaining -= 1
                    return true
                }
                if fail { throw Self.staleRootError }
                return .init(sighting: .perception(condition.query, in: present), snapshot: present)
            },
            probeCoverage: { _ in nil }
        )
        #expect(run.terminal == .satisfied)
        #expect(run.outcome?.state == .present)
        #expect(run.lastReadError == nil)
    }

    @Test("Only retryable failures until the deadline end as timedOut with the last error")
    func transientFailureTimesOut() async throws {
        let condition = try ElementWaitCondition(query: ElementQuery(value: "Done"), until: .appears)
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 1_000, pollIntervalMilliseconds: 100),
            deadline: 1_000_000_000,
            clock: ElementWaitClock(),
            read: { throw Self.staleRootError },
            probeCoverage: { _ in nil }
        )
        #expect(run.terminal == .timedOut)
        #expect(run.lastReadError == .capabilityUnavailable)
        #expect(run.failureCode == nil)
        #expect(run.outcome == nil)
    }

    @Test("A truncated tree cannot establish absence", arguments: [ElementWaitUntil.disappears, .appears, .actionable])
    func truncatedMiss(until: ElementWaitUntil) async throws {
        let partial = try ElementWaitFixture.snapshot([.button(label: "Other")], truncated: true)
        let run = try await observeSnapshots([partial], until: until)
        #expect(run.terminal == .timedOut)
        #expect(run.lastReadError == .capabilityUnavailable)
        #expect(run.outcome == nil)
        #expect(run.lastSnapshot == partial)
    }

    @Test("A partial tree with only an offscreen match waits for a complete read of the screen")
    func truncatedOffscreenMatch() async throws {
        let partial = try ElementWaitFixture.snapshot([.button(label: "Done", y: 900)], truncated: true)
        let complete = try ElementWaitFixture.snapshot([.button(label: "Done")])
        let run = try await observeSnapshots([partial, complete], until: .disappears)
        #expect(run.terminal == .timedOut)
        #expect(run.lastReadError == nil)
        #expect(run.outcome?.state == .present)
    }

    @Test("A complete read can confirm disappearance after a partial one")
    func completeAfterTruncation() async throws {
        let partial = try ElementWaitFixture.snapshot([.button(label: "Other")], truncated: true)
        let complete = try ElementWaitFixture.snapshot([.button(label: "Other")])
        let run = try await observeSnapshots([partial, complete], until: .disappears)
        #expect(run.terminal == .satisfied)
        #expect(run.lastSnapshot == complete)
        #expect(run.outcome?.state == .notFound)
    }

    @Test("An on-screen match still establishes presence in a truncated tree")
    func truncatedHit() async throws {
        let partial = try ElementWaitFixture.snapshot([.button(label: "Done")], truncated: true)
        let run = try await observeSnapshots([partial], until: .appears)
        #expect(run.terminal == .satisfied)
        #expect(run.outcome?.state == .present)
    }

    @Test("A failed final read keeps the last completed sighting and reports the read error")
    func incompleteAfterMiss() async throws {
        let complete = try ElementWaitFixture.snapshot([.button(label: "Other")])
        let partial = try ElementWaitFixture.snapshot([.button(label: "Other")], truncated: true)
        let run = try await observeSnapshots([complete, partial], until: .appears)
        #expect(run.terminal == .timedOut)
        #expect(run.outcome?.state == .notFound)
        #expect(run.observationCount == 1)
        #expect(run.lastReadError == .capabilityUnavailable)
    }

    private func observeSnapshots(
        _ snapshots: [PerceptionSnapshot],
        until: ElementWaitUntil
    ) async throws -> SynchronizationEngine.ElementWaitRun {
        let condition = try ElementWaitCondition(query: ElementQuery(value: "Done"), until: until)
        let script = ElementSnapshotScript(snapshots)
        return try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 300, pollIntervalMilliseconds: 100),
            deadline: 300_000_000,
            clock: ElementWaitClock(),
            read: {
                let snapshot = try await script.next()
                return .init(sighting: .perception(condition.query, in: snapshot), snapshot: snapshot)
            },
            probeCoverage: { _ in nil }
        )
    }

    @Test("A session-ending retryable error still fails fast")
    func sessionEndingFailsFast() async throws {
        let condition = try ElementWaitCondition(query: ElementQuery(value: "x"), until: .disappears)
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 1_000),
            deadline: 1_000_000_000,
            clock: ElementWaitClock(),
            read: { throw TrailError(code: .deviceChanged, message: "restarted", retryable: true) },
            probeCoverage: { _ in nil }
        )
        #expect(run.terminal == .failed)
        #expect(run.failureCode == .deviceChanged)
    }

    @Test("Perception sighting counts on-screen candidates for disappears")
    func perceptionSighting() throws {
        let snapshot = try ElementWaitFixture.snapshot([
            .button(label: "Row", y: 20),
            .button(label: "Row", y: 900),
        ])
        let sighting = ElementSighting.perception(try ElementQuery(value: "Row"), in: snapshot)
        #expect(sighting.candidateCount == 2)
        #expect(sighting.onScreenCandidateCount == 1)
        // Same narrowing as the tap: of two rows, the one on screen is the target.
        #expect(sighting.element?.onScreen == true)
        #expect(sighting.element?.frameInScreenPoints?.y == 20)
        let indexed = ElementSighting.perception(try ElementQuery(value: "Row", index: 1), in: snapshot)
        #expect(indexed.element?.onScreen == false)
        #expect(indexed.element?.activationPoint == nil)
    }

    @Test("The tap's tree rule covers the element: something that acts drawn later on top")
    func treeCoverage() async throws {
        let snapshot = try ElementWaitFixture.snapshot([
            .button(label: "Next"),
            .button(label: "Overlay", x: 5, y: 15),
        ])
        let sighting = ElementSighting.perception(try ElementQuery(value: "Next"), in: snapshot)
        #expect(sighting.treeCoveredBy == "Overlay")
        #expect(sighting.grounding != nil)

        let condition = try ElementWaitCondition(query: ElementQuery(value: "Next"), until: .actionable)
        let probes = Mutex(0)
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 300, pollIntervalMilliseconds: 100),
            deadline: 300_000_000,
            clock: ElementWaitClock(),
            read: { .init(sighting: .perception(condition.query, in: snapshot), snapshot: snapshot) },
            probeCoverage: { _ in
                probes.withLock { $0 += 1 }
                return .clear
            }
        )
        #expect(run.terminal == .timedOut)
        #expect(run.outcome?.state == .covered)
        #expect(run.outcome?.coveredBy == "Overlay")
        // The tree already answered; the platform hit-test is not asked.
        #expect(probes.withLock { $0 } == 0)
    }

    private static let permissionOwner = "com.google.android.permissioncontroller"

    private static func permissionDialog() throws -> PerceptionSnapshot {
        try ElementWaitFixture.snapshot(
            [
                .button(
                    identifier: "com.android.permissioncontroller:id/permission_allow_button",
                    label: "Allow"
                ),
            ],
            systemOwner: permissionOwner
        )
    }

    @Test("A miss behind a system dialog is systemOverlay with its owner, not notFound")
    func systemOverlayWhileNotFound() async throws {
        let snapshot = try Self.permissionDialog()
        let query = try ElementQuery(accessibilityIdentifier: "home.title")
        let sighting = ElementSighting.perception(query, in: snapshot)
        #expect(sighting.systemOverlayOwner == Self.permissionOwner)

        // The dialog's own element is an ordinary hit.
        let allow = ElementSighting.perception(
            try ElementQuery(accessibilityIdentifier: "com.android.permissioncontroller:id/permission_allow_button"),
            in: snapshot
        )
        #expect(allow.systemOverlayOwner == nil)
        #expect(allow.element != nil)

        // An index past the matches is a plain miss, as for the tap.
        let past = ElementSighting.perception(
            try ElementQuery(accessibilityIdentifier: "com.android.permissioncontroller:id/permission_allow_button", index: 3),
            in: snapshot
        )
        #expect(past.systemOverlayOwner == nil)

        // No system surface: the same miss is notFound.
        let plain = try ElementWaitFixture.snapshot([.button(label: "Other")])
        #expect(ElementSighting.perception(query, in: plain).systemOverlayOwner == nil)

        let condition = try ElementWaitCondition(query: query, until: .appears)
        let reads = Mutex(0)
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 300, pollIntervalMilliseconds: 100),
            deadline: 300_000_000,
            clock: ElementWaitClock(),
            read: {
                reads.withLock { $0 += 1 }
                return .init(sighting: .perception(condition.query, in: snapshot), snapshot: snapshot)
            },
            probeCoverage: { _ in nil }
        )
        // Keeps waiting until the deadline (the user may answer the dialog), then reports it.
        #expect(run.terminal == .timedOut)
        #expect(reads.withLock { $0 } > 1)
        #expect(run.outcome?.state == .systemOverlay)
        #expect(run.outcome?.systemOwner == Self.permissionOwner)
        #expect(run.outcome?.satisfied == false)
    }

    @Test("The element appearing once the dialog is answered satisfies the wait")
    func satisfiedAfterDialogDismissed() async throws {
        let covered = try Self.permissionDialog()
        let clear = try ElementWaitFixture.snapshot([.button(identifier: "home.title", label: "Home")])
        let script = ElementSnapshotScript([covered, covered, clear])
        let condition = try ElementWaitCondition(
            query: ElementQuery(accessibilityIdentifier: "home.title"),
            until: .appears
        )
        let run = try await SynchronizationEngine.observeElement(
            condition: condition,
            policy: try InputCompletionPolicy(mode: .element, timeoutMilliseconds: 1000, pollIntervalMilliseconds: 100),
            deadline: 1_000_000_000,
            clock: ElementWaitClock(),
            read: {
                let snapshot = try await script.next()
                return .init(sighting: .perception(condition.query, in: snapshot), snapshot: snapshot)
            },
            probeCoverage: { _ in nil }
        )
        #expect(run.terminal == .satisfied)
        #expect(run.outcome?.state == .present)
        #expect(run.outcome?.systemOwner == nil)
        #expect(run.stateChanged)
    }

    @Test("disappears keeps its absence rule under a system surface")
    func disappearsIgnoresOverlay() throws {
        let snapshot = try Self.permissionDialog()
        let sighting = ElementSighting.perception(try ElementQuery(accessibilityIdentifier: "home.title"), in: snapshot)
        let condition = try ElementWaitCondition(query: ElementQuery(accessibilityIdentifier: "home.title"), until: .disappears)
        let verdict = ElementWaitEvaluator.evaluate(sighting, condition: condition, previousFrame: nil)
        #expect(verdict.state == .notFound)
    }
}

enum ElementWaitFixture {
    struct Node {
        var identifier: String?
        var label: String?
        var enabled = true
        var x: Double = 10
        var y: Double = 20

        static func button(
            identifier: String? = nil,
            label: String? = nil,
            enabled: Bool = true,
            x: Double = 10,
            y: Double = 20
        ) -> Node {
            Node(identifier: identifier, label: label, enabled: enabled, x: x, y: y)
        }
    }

    static func element(
        frame: ScreenRect,
        enabled: Bool = true,
        onScreen: Bool = true
    ) -> ElementWaitElement {
        ElementWaitElement(
            label: "Total: 3",
            role: .button,
            frameInScreenPoints: frame,
            enabled: enabled,
            onScreen: onScreen,
            activationPoint: onScreen ? try? NormalizedPoint(x: 0.5, y: 0.5) : nil
        )
    }

    /// A 100×200 pt screen with the given buttons under one application root.
    /// `systemOwner` makes the root a system `window` over the app, the shape of an Android
    /// permission dialog (or SpringBoard's tree on iOS): its children are the surface's own.
    static func snapshot(
        _ nodes: [Node],
        id: String = "snapshot",
        systemOwner: String? = nil,
        truncated: Bool = false
    ) throws -> PerceptionSnapshot {
        let applicationID = "app.fixture"
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            scale: 2
        )
        var platformNodes = [
            PlatformPerceptionNode(
                index: 0,
                parentIndex: nil,
                role: systemOwner == nil ? .application : .window,
                platformRole: "Application",
                frameInScreenPoints: try ScreenRect(x: 0, y: 0, width: 100, height: 200),
                enabled: true,
                systemOwner: systemOwner
            ),
        ]
        for (offset, node) in nodes.enumerated() {
            platformNodes.append(PlatformPerceptionNode(
                index: offset + 1,
                parentIndex: 0,
                role: .button,
                platformRole: "Button",
                accessibilityIdentifier: node.identifier,
                label: node.label,
                frameInScreenPoints: try ScreenRect(x: node.x, y: node.y, width: 30, height: 20),
                enabled: node.enabled
            ))
        }
        return try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(
                applicationID: applicationID,
                geometry: geometry,
                nodes: platformNodes,
                truncated: truncated,
                truncationReason: truncated ? "node_limit" : nil
            ),
            request: PerceptionRequest(applicationID: applicationID),
            snapshotID: id,
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: 0,
            capturedAtMonotonicNanoseconds: 1
        )
    }
}

private actor ElementSnapshotScript {
    private let values: [PerceptionSnapshot]
    private var index = 0

    init(_ values: [PerceptionSnapshot]) {
        self.values = values
    }

    func next() throws -> PerceptionSnapshot {
        let value = values[min(index, values.count - 1)]
        index += 1
        return value
    }
}

private final class ElementWaitClock: RuntimeClock, Sendable {
    private let instant = Mutex<UInt64>(0)

    func now() -> UInt64 {
        instant.withLock { $0 }
    }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        try Task.checkCancellation()
        instant.withLock { current in
            current = max(current, deadline)
        }
    }
}
