import Testing
import TrailAndroidShared
@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

@Suite("Android logcat subprocess owner")
struct AndroidLogFollowerTests {
    @Test("A dropped aggregate keeps its full line count across the provider buffer")
    func preservesAggregatedDropWeight() async throws {
        let pair = AsyncThrowingStream<
            LogFollowProviderEvent,
            any Error
        >.makeStream(bufferingPolicy: .bufferingOldest(1))
        var emitter = AndroidLogProviderEmitter(continuation: pair.continuation)
        var iterator = pair.stream.makeAsyncIterator()

        emitter.emit(.entry(LogEntry(raw: "first", severity: .info, message: "first")))
        try emitter.emit(.dropped(LogFollowDrop(count: 7, reason: .bufferOverflow)))
        _ = try await iterator.next()

        emitter.emit(.entry(LogEntry(raw: "second", severity: .info, message: "second")))
        let aggregated = try await iterator.next()
        if case let .some(.dropped(drop)) = aggregated {
            #expect(drop.count == 7)
            #expect(drop.reason == .bufferOverflow)
        } else {
            Issue.record("Expected the seven-line overflow marker")
        }

        emitter.finish()
        let final = try await iterator.next()
        if case let .some(.dropped(drop)) = final {
            #expect(drop.count == 1)
        } else {
            Issue.record("Expected the subsequently dropped entry marker")
        }
        #expect(try await iterator.next() == nil)
    }

    @Test(
        "A boot swap terminates follow with device_changed and closes its source",
        .timeLimit(.minutes(1)),
    )
    func bootSwapTerminatesFollow() async throws {
        let changedBoot = "ffffffff-eeee-4ddd-8ccc-bbbbbbbbbbbb"
        try await withAndroidObservabilityFixture(
            domainResponses: [:],
            observedBootIdentities: [AndroidObservabilityFixture.bootIdentity, changedBoot],
        ) { fixture in
            let provider = fixture.provider
            let context = fixture.context
            let initial = try await provider.requireInstance(for: context)
            let source = ObservabilityLogSourceFixture()
            let gate = ObservabilityAsyncGate()
            let subscription = await provider.makeLogFollowSubscription(
                source: source.source,
                context: context,
                bootFenceMonitor: {
                    await gate.wait()
                    try await provider.confirmInstance(initial, for: context)
                },
            )
            try await closingOnExit({ await subscription.close() }) {
                var iterator = subscription.events.makeAsyncIterator()

                await gate.open()
                do {
                    _ = try await iterator.next()
                    Issue.record("Expected device_changed from the follow boot fence")
                } catch let error as TrailError {
                    #expect(error.code == .deviceChanged)
                    #expect(error.retryable)
                    #expect(error.details.contains(.init(key: "actualBootIdentity", value: changedBoot)))
                }
                // The fence error must not outrun native teardown. A consumer that observes
                // `device_changed` can immediately acquire the replacement Session without leaving the
                // old adb producer alive.
                #expect(await source.state.closeCount == 1)
            }
            #expect(await source.state.closeCount == 1)
        }
    }

    @Test(
        "The follow boot fence re-reads the instance only on a device-list change, not on a beat",
        .timeLimit(.minutes(1)),
    )
    func bootFenceWakesOnDeviceListChange() async throws {
        let changedBoot = "ffffffff-eeee-4ddd-8ccc-bbbbbbbbbbbb"
        try await withAndroidObservabilityFixture(
            domainResponses: [:],
            // The resolver read for the instance, the fence's first confirmation, then the swap.
            observedBootIdentities: [
                AndroidObservabilityFixture.bootIdentity,
                AndroidObservabilityFixture.bootIdentity,
                changedBoot,
            ],
        ) { fixture in
            let provider = fixture.provider
            let context = fixture.context
            let initial = try await provider.requireInstance(for: context)
            let (changes, signal) = AsyncStream<Void>.makeStream()
            let finished = FenceFinished()
            let fence = Task {
                defer { Task { await finished.mark() } }
                try await provider.monitorLogFollowBootFence(
                    instance: initial,
                    context: context,
                    changes: changes,
                    safetyInterval: .seconds(3_600),
                )
            }
            // The fence has read the instance twice (the resolver, then its first confirmation) and
            // now idles: without a change nothing reads it again, so the swap goes unseen.
            await fixture.executor.waitUntilCommandCount(
                ["-s", AndroidObservabilityFixture.serial, "shell", "cat", "/proc/sys/kernel/random/boot_id"],
                count: 2,
            )
            #expect(!(await finished.value))

            signal.yield()
            do {
                try await fence.value
                Issue.record("Expected device_changed once the device list changed")
            } catch let error as TrailError {
                #expect(error.code == .deviceChanged)
            }
            signal.finish()
        }
    }

    #if !os(Windows)
        @Test("Closing a live source cancels and reaps its subprocess", .timeLimit(.minutes(1)))
        func closeReapsLiveProcess() async throws {
            let source = try await AndroidSubprocessLogFollower().open(
                AndroidCommand(
                    executable: "/bin/sh",
                    arguments: [
                        "-c",
                        "printf 'ready\\n'; trap 'exit 0' INT TERM; while :; do sleep 1; done",
                    ],
                ),
                maximumLineBytes: 1024,
                bufferCapacity: 8,
            )
            var iterator = source.events.makeAsyncIterator()
            let first = try await iterator.next()
            if case let .some(.line(line)) = first {
                #expect(line == "ready")
            } else {
                Issue.record("Expected the process readiness line")
            }

            async let firstClose: Void = source.close()
            async let secondClose: Void = source.close()
            _ = await (firstClose, secondClose)
            #expect(try await iterator.next() == nil)
            // Idempotence is part of the owner boundary and must not signal an already reaped PID.
            await source.close()
        }

        @Test("Nonzero exit is sanitized into a typed stream failure")
        func nonzeroExitIsTyped() async throws {
            let source = try await AndroidSubprocessLogFollower().open(
                AndroidCommand(
                    executable: "/bin/sh",
                    arguments: ["-c", "printf 'secret path' >&2; exit 7"],
                ),
                maximumLineBytes: 1024,
                bufferCapacity: 8,
            )
            do {
                for try await _ in source.events {}
                Issue.record("Expected stream failure")
            } catch let error as TrailError {
                #expect(error.code == .hostTransportUnavailable)
                #expect(error.retryable)
                #expect(error.details == [.init(key: "exitCode", value: "7")])
                #expect(!error.message.contains("secret"))
            }
            await source.close()
        }
    #endif
}

/// Whether a task under test has ended.
private actor FenceFinished {
    private(set) var value = false

    func mark() { value = true }
}
