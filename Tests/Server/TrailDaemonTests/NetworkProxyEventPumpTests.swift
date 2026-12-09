import Testing
import TrailTools
import TrailLogging
@testable import TrailDaemon

@Suite("Network proxy event pump")
struct NetworkProxyEventPumpTests {
    @Test("events preserve ingress order")
    func preservesOrder() async throws {
        let recorder = PumpRecorder()
        let pump = NetworkProxyEventPump(
            logger: TrailLogger(.daemon, "tests"),
            eventSink: { event in await recorder.record(.event(event.flowID)) },
            droppedSink: { count in await recorder.record(.dropped(count)) }
        )

        pump.offer(try Self.event(index: 1))
        pump.offer(try Self.event(index: 2))
        pump.offer(try Self.event(index: 3))
        await pump.finish()

        #expect(await recorder.deliveries == [
            .event("flow-1"),
            .event("flow-2"),
            .event("flow-3"),
        ])
    }

    @Test("bounded overflow emits an explicit drop before retained events")
    func boundedOverflow() async throws {
        let recorder = PumpRecorder()
        let gate = PumpGate()
        let pump = NetworkProxyEventPump(
            maximumEvents: 2,
            maximumBytes: 1_024 * 1_024,
            logger: TrailLogger(.daemon, "tests"),
            eventSink: { event in
                await recorder.record(.event(event.flowID))
                if event.flowID == "flow-1" { await gate.arriveAndWait() }
            },
            droppedSink: { count in await recorder.record(.dropped(count)) }
        )

        pump.offer(try Self.event(index: 1))
        await gate.waitForArrival()
        pump.offer(try Self.event(index: 2))
        pump.offer(try Self.event(index: 3))
        pump.offer(try Self.event(index: 4))
        await gate.open()
        await pump.finish()

        #expect(await recorder.deliveries == [
            .event("flow-1"),
            .dropped(1),
            .event("flow-3"),
            .event("flow-4"),
        ])
    }

    @Test("finish returns only after an accepted event finishes draining")
    func finishDrains() async throws {
        let recorder = PumpRecorder()
        let gate = PumpGate()
        let completion = PumpCompletion()
        let pump = NetworkProxyEventPump(
            logger: TrailLogger(.daemon, "tests"),
            eventSink: { event in
                await gate.arriveAndWait()
                await recorder.record(.event(event.flowID))
            },
            droppedSink: { count in await recorder.record(.dropped(count)) }
        )
        pump.offer(try Self.event(index: 1))
        await gate.waitForArrival()

        let finishing = Task {
            await completion.markStarted()
            await pump.finish()
            await completion.markFinished()
        }
        await completion.waitForStart()
        await Task.yield()
        #expect(!(await completion.finished))

        await gate.open()
        await finishing.value

        #expect(await completion.finished)
        #expect(await recorder.deliveries == [.event("flow-1")])
    }

    private static func event(index: Int) throws -> NetworkEvent {
        try .request(
            flowID: "flow-\(index)",
            observedAt: "2026-08-02T12:00:0\(index)Z",
            monotonicNanoseconds: UInt64(index),
            method: "GET",
            url: "https://example.test/\(index)",
            headers: ["accept": ["application/json"]]
        )
    }
}

private enum PumpDelivery: Sendable, Hashable {
    case event(String)
    case dropped(Int)
}

private actor PumpRecorder {
    private(set) var deliveries: [PumpDelivery] = []

    func record(_ delivery: PumpDelivery) {
        deliveries.append(delivery)
    }
}

private actor PumpCompletion {
    private var started = false
    private(set) var finished = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func markStarted() {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
    }

    func waitForStart() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func markFinished() {
        finished = true
    }
}

private actor PumpGate {
    private var arrived = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var release: CheckedContinuation<Void, Never>?

    func arriveAndWait() async {
        arrived = true
        let waiters = arrivalWaiters
        arrivalWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { release = $0 }
    }

    func waitForArrival() async {
        guard !arrived else { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func open() {
        release?.resume()
        release = nil
    }
}
