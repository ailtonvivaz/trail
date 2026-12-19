import CoreGraphics
import Dispatch
import Testing
import TrailIOSSimulator
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailIOSSimulatorTools

@Suite("Optional simulator video accessibility reads")
struct IOSVideoReadinessGateTests {
    private let gate = IOSVideoReadinessGate()
    private let tree: IOSAccessibilityTree

    init() throws {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 200, height: 400),
            pixelSize: ScreenPixelSize(width: 400, height: 800), scale: 2
        )
        tree = IOSAccessibilityTree(geometry: geometry, nodes: [], rootProcessID: 1, truncationReason: nil)
    }

    @Test("Each request gets at most 20 ms of the original 300 ms, including time spent waiting to start")
    func deadline() {
        let start = DispatchTime.now()
        let budget = IOSVideoReadinessBudget(start: start)
        #expect(budget.requestDeadline(at: start) == start + .milliseconds(20))
        #expect(budget.requestDeadline(at: start + .milliseconds(295)) == start + .milliseconds(300))
        #expect(budget.requestDeadline(at: start + .milliseconds(300)) == nil)
    }

    @Test("An abandoned token discards a late answer without closing another token")
    func lateAnswer() async {
        let abandoned = IOSVideoReadinessBudget()
        let current = IOSVideoReadinessBudget()
        abandoned.finish()
        abandoned.finish(tree)
        current.finish(tree)
        var first = abandoned.result.makeAsyncIterator()
        var second = current.result.makeAsyncIterator()
        #expect(await first.next() == nil)
        #expect(await second.next() == tree)
        #expect(abandoned.requestDeadline() == nil)
    }

    @Test("The shared bridge declines video while an interactive read owns it")
    func interactiveFirst() async throws {
        let result = try await gate.interactive {
            try await gate.sample {
                Issue.record("The optional read entered a busy translator")
                return nil
            }
        }
        #expect(result == nil)
    }

    @Test("An interactive read preempts the sample while its native call is still outstanding", .timeLimit(.minutes(1)))
    func videoFirst() async throws {
        let read = FakeStageBarrier(open: false)
        let finished = FakeStageBarrier()
        let pending = Task { [gate, tree] in
            try await gate.sample {
                await read.arriveAndWait()
                await finished.arriveAndWait()
                return tree
            }
        }
        await read.waitForArrivals(1)
        let result = await gate.interactive { 42 }
        #expect(result == 42)
        #expect(try await pending.value == nil)
        let second = try await gate.sample {
            Issue.record("A new sample started while the previous traversal was still outstanding")
            return nil
        }
        #expect(second == nil)
        await read.open()
        await finished.waitForArrivals(1)
    }

    @Test("Cancellation releases the caller without waiting for a synchronous native call", .timeLimit(.minutes(1)))
    func cancellation() async throws {
        let read = FakeStageBarrier(open: false)
        let finished = FakeStageBarrier()
        let pending = Task { [gate] in
            try await gate.sample {
                await read.arriveAndWait()
                await finished.arriveAndWait()
                return nil
            }
        }
        await read.waitForArrivals(1)
        pending.cancel()
        await #expect(throws: CancellationError.self) { try await pending.value }
        await read.open()
        await finished.waitForArrivals(1)
    }

    @Test("A reader without the bounded bridge never falls back to interactive perception")
    func unsupported() async throws {
        let adapter = IOSAccessibilitySurfaceAdapter(inspector: InteractiveOnly())
        let result = try await adapter.videoReadinessTree(deviceID: "example", geometry: tree.geometry)
        #expect(result == nil)
    }

    private struct InteractiveOnly: IOSSimulatorAccessibilityInspecting {
        func captureTree(deviceUDID: String, geometry: ScreenGeometry) async throws -> [AccessibilityNode] {
            Issue.record("The video used an unbounded accessibility read")
            return []
        }

        func hitTest(
            deviceUDID: String, pointsInScreenPoints: [CGPoint], geometry: ScreenGeometry
        ) async throws -> [AccessibilityNode?] {
            Issue.record("The video requested interactive hit tests")
            return []
        }
    }
}
