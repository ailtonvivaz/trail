import Foundation
import SwiftUI
import Testing
import TrailClient
@testable import TrailMirror

@Suite("Live screen text pump")
@MainActor
struct ScreenTextPumpTests {
    @Test("Text stays ordered, coalesces behind one in-flight batch, and never sends concurrently")
    func serializedCoalescing() async {
        let probe = TextSenderProbe()
        let pump = ScreenTextPump()
        pump.activate()

        #expect(enqueue("a", into: pump, probe: probe))
        await probe.waitForBatchCount(1)
        #expect(enqueue("b", into: pump, probe: probe))
        #expect(enqueue("c", into: pump, probe: probe))
        #expect(pump.bufferedUTF8ByteCount == 3)

        await probe.releaseOne()
        await probe.waitForBatchCount(2)
        await probe.releaseOne()
        await pump.cancelAndWait()

        let snapshot = await probe.snapshot()
        #expect(snapshot.inputs == [.text("a"), .text("bc")])
        #expect(snapshot.maximumConcurrentSends == 1)
        #expect(pump.bufferedUTF8ByteCount == 0)
        #expect(!pump.isActive)
    }

    @Test("The 16 KiB bound is measured in UTF-8 without admitting overflow")
    func utf8Bound() async {
        let pump = ScreenTextPump()
        let probe = TextSenderProbe()
        pump.activate()
        let exactLimit = String(repeating: "é", count: 8_192)

        #expect(exactLimit.utf8.count == ScreenTextPump.maximumBufferedUTF8Bytes)
        #expect(enqueue(exactLimit, into: pump, probe: probe))
        #expect(!enqueue("x", into: pump, probe: probe))
        #expect(pump.bufferedUTF8ByteCount == ScreenTextPump.maximumBufferedUTF8Bytes)

        pump.cancel()
        await pump.cancelAndWait()
        #expect(pump.bufferedUTF8ByteCount == 0)
    }

    @Test("Cancellation drops pending text but waits for the acknowledged in-flight batch")
    func cancellationWaitsForInFlightBatch() async {
        let probe = TextSenderProbe()
        let pump = ScreenTextPump()
        pump.activate()

        #expect(enqueue("sent", into: pump, probe: probe))
        await probe.waitForBatchCount(1)
        #expect(enqueue("pending", into: pump, probe: probe))
        pump.cancel()
        #expect(!pump.isAccepting)
        #expect(pump.isActive)

        await probe.releaseOne()
        await pump.cancelAndWait()

        let snapshot = await probe.snapshot()
        #expect(snapshot.inputs == [.text("sent")])
        #expect(!pump.isActive)
        #expect(pump.bufferedUTF8ByteCount == 0)
    }

    @Test("Device keys keep their exact order between adjacent text batches")
    func keysRemainOrderedWithText() async {
        let probe = TextSenderProbe()
        let pump = ScreenTextPump()
        pump.activate()

        #expect(enqueue("a", into: pump, probe: probe))
        await probe.waitForBatchCount(1)
        #expect(enqueue("b", into: pump, probe: probe))
        #expect(enqueue(.key(.return), into: pump, probe: probe))
        #expect(enqueue("c", into: pump, probe: probe))

        for expectedCount in 2...4 {
            await probe.releaseOne()
            await probe.waitForBatchCount(expectedCount)
        }
        await probe.releaseOne()
        await pump.cancelAndWait()

        let snapshot = await probe.snapshot()
        #expect(snapshot.inputs == [
            .text("a"),
            .text("b"),
            .key(.return),
            .text("c"),
        ])
        #expect(snapshot.maximumConcurrentSends == 1)
    }

    @Test("The keyboard mapper preserves device keys and leaves host shortcuts alone")
    func keyboardMapping() {
        #expect(mapped(.return) == .key(.return))
        #expect(mapped(.delete) == .key(.deleteBackward))
        #expect(mapped(.tab) == .key(.tab))
        #expect(mapped(.escape) == .key(.escape))
        #expect(mapped(.upArrow) == .key(.arrowUp))
        #expect(mapped(.downArrow) == .key(.arrowDown))
        #expect(mapped(.leftArrow) == .key(.arrowLeft))
        #expect(mapped(.rightArrow) == .key(.arrowRight))
        #expect(mapped("a", characters: "a") == .text("a"))
        #expect(mapped("é", characters: "é", modifiers: [.option]) == .text("é"))
        #expect(mapped("q", characters: "q", modifiers: [.command]) == nil)
        #expect(mapped(.deleteForward) == nil)
    }

    @Test("The Mac's Delete key (U+007F, which SwiftUI calls deleteForward) deletes backward; fn-Delete does not")
    func macDeleteKey() {
        #expect(mapped(.deleteForward, characters: "\u{7F}") == .key(.deleteBackward))
        #expect(mapped(KeyEquivalent("\u{F728}"), characters: "\u{F728}") == nil)
    }

    private func enqueue(
        _ text: String,
        into pump: ScreenTextPump,
        probe: TextSenderProbe
    ) -> Bool {
        pump.enqueue(
            .text(text),
            sender: { input in await probe.send(input) },
            onFailure: { error in Issue.record("Unexpected text-pump failure: \(error)") }
        )
    }

    private func enqueue(
        _ input: ScreenKeyboardInput,
        into pump: ScreenTextPump,
        probe: TextSenderProbe
    ) -> Bool {
        pump.enqueue(
            input,
            sender: { value in await probe.send(value) },
            onFailure: { error in Issue.record("Unexpected keyboard-pump failure: \(error)") }
        )
    }

    private func mapped(
        _ key: KeyEquivalent,
        characters: String = "",
        modifiers: EventModifiers = []
    ) -> ScreenKeyboardInput? {
        ScreenKeyboardInputMapper.input(
            key: key,
            characters: characters,
            modifiers: modifiers
        )
    }
}

private actor TextSenderProbe {
    struct Snapshot: Sendable {
        let inputs: [ScreenKeyboardInput]
        let maximumConcurrentSends: Int
    }

    private var inputs: [ScreenKeyboardInput] = []
    private var availablePermits = 0
    private var concurrentSends = 0
    private var maximumConcurrentSends = 0
    private var sendWaiters: [CheckedContinuation<Void, Never>] = []
    private var countWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func send(_ input: ScreenKeyboardInput) async {
        concurrentSends += 1
        maximumConcurrentSends = max(maximumConcurrentSends, concurrentSends)
        inputs.append(input)
        resumeCountWaiters()
        if availablePermits > 0 {
            availablePermits -= 1
        } else {
            await withCheckedContinuation { continuation in
                sendWaiters.append(continuation)
            }
        }
        concurrentSends -= 1
    }

    func releaseOne() {
        guard !sendWaiters.isEmpty else {
            availablePermits += 1
            return
        }
        sendWaiters.removeFirst().resume()
    }

    func waitForBatchCount(_ count: Int) async {
        guard inputs.count < count else { return }
        await withCheckedContinuation { continuation in
            countWaiters.append((count, continuation))
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(
            inputs: inputs,
            maximumConcurrentSends: maximumConcurrentSends
        )
    }

    private func resumeCountWaiters() {
        var remaining: [(Int, CheckedContinuation<Void, Never>)] = []
        for waiter in countWaiters {
            if inputs.count >= waiter.0 {
                waiter.1.resume()
            } else {
                remaining.append(waiter)
            }
        }
        countWaiters = remaining
    }
}
