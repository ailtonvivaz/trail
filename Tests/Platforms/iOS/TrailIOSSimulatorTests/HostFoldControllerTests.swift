import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailIOSSimulator

/// Every wait of the controller (poll, sweep frame, backoff, settle re-check) runs on a virtual
/// `TestClock`; no test waits real time and nothing spins. A test moves time in one of two ways:
/// `run(_:)` answers the controller's own poll and sweep-frame sleeps (each one is an event, so
/// the loop blocks between them), or the test advances the clock itself where the production code
/// sleeps for longer (backoff, orientation confirm, capability query).
@Suite("Host fold controller (CoreDevice)", .timeLimit(.minutes(1)))
final class HostFoldControllerTests: Sendable {
    private let clock = TestClock(now: 1_000_000_000)

    @Test("A read reports the settled panel, the guest's angle and the matching pose")
    func readsClosed() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0)
        let controller = makeController(device)
        let state = try await ready(controller)
        #expect(state.posture == .folded)
        #expect(state.hingeAngleDegrees == 0)
        #expect(state.displayIdentifier == 1)
        #expect(state.panelCount == 2)
        #expect(state.orientation == .portrait)
        #expect(state.pose == .closed)
        await controller.close()
        #expect(device.isClosed)
    }

    @Test("A pose sweeps the hinge, sets the orientation and waits for its panel")
    func posesBook() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0)
        let controller = makeController(device)
        try await ready(controller)
        let state = try await change(controller, DeviceFoldChangeRequest(target: .pose(.laptop), sweepMilliseconds: 40))
        #expect(state.posture == .unfolded)
        #expect(state.displayIdentifier == 3)
        #expect(state.orientation == .landscapeLeft)
        #expect(state.pose == .laptop)
        let hinge = device.hingeWrites
        #expect(hinge.count > 1, "A non-zero sweep plays intermediate angles.")
        #expect(hinge.last == 110)
        #expect(zip(hinge, hinge.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(device.orientationWrites == [.landscapeLeft])
        await controller.close()
    }

    @Test("A pose held another way keeps that orientation instead of its own")
    func poseHeldAnotherWay() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0)
        let controller = makeController(device)
        try await ready(controller)
        let state = try await change(
            controller,
            DeviceFoldChangeRequest(target: .pose(.book), orientation: .landscapeLeft, sweepMilliseconds: 0)
        )
        #expect(state.posture == .unfolded)
        #expect(state.orientation == .landscapeLeft)
        #expect(device.hingeWrites.last == 130)
        #expect(device.orientationWrites.last == .landscapeLeft)
        await controller.close()
    }

    @Test("A tent from an open fold closes first, so the cover is lit at 50°")
    func tentFromOpenPassesThroughClosed() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 130)
        let controller = makeController(device)
        try await ready(controller)
        let state = try await change(controller, DeviceFoldChangeRequest(target: .pose(.tent), sweepMilliseconds: 0))
        #expect(device.hingeWrites == [0, 50])
        #expect(state.posture == .folded)
        #expect(state.pose == .tent)
        #expect(device.orientationWrites == [.landscapeLeft])
        await controller.close()
    }

    @Test("A tent from the closed fold opens straight to 50°")
    func tentFromClosedOpensDirectly() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0)
        let controller = makeController(device)
        try await ready(controller)
        let state = try await change(controller, DeviceFoldChangeRequest(target: .pose(.tent), sweepMilliseconds: 0))
        #expect(device.hingeWrites == [50])
        #expect(state.pose == .tent)
        await controller.close()
    }

    @Test("From a tent, the inner panel is reached upright and through the closed fold")
    func laptopFromTent() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0)
        let controller = makeController(device)
        try await ready(controller)
        _ = try await change(controller, DeviceFoldChangeRequest(target: .pose(.tent), sweepMilliseconds: 0))
        let state = try await change(controller, DeviceFoldChangeRequest(target: .pose(.laptop), sweepMilliseconds: 0))
        // Measured: from a 70° tent the guest keeps the cover lit at 110°; from 0° it does not.
        #expect(device.hingeWrites == [50, 0, 110])
        #expect(device.orientationWrites == [.landscapeLeft, .portrait, .landscapeLeft])
        #expect(state.pose == .laptop)
        await controller.close()
    }

    @Test("Open from a tent lights the inner panel upright, then turns back to how it was held")
    func openFromTentKeepsHolding() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0)
        let controller = makeController(device)
        try await ready(controller)
        _ = try await change(controller, DeviceFoldChangeRequest(target: .pose(.tent), sweepMilliseconds: 0))
        let state = try await change(controller, DeviceFoldChangeRequest(target: .pose(.open), sweepMilliseconds: 0))
        #expect(device.hingeWrites == [50, 0, 180])
        #expect(device.orientationWrites == [.landscapeLeft, .portrait, .landscapeLeft])
        #expect(state.orientation == .landscapeLeft)
        #expect(state.pose == .open)
        await controller.close()
    }

    @Test("Open names no orientation: the device is not turned")
    func openDoesNotTurn() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0)
        let controller = makeController(device)
        try await ready(controller)
        let state = try await change(controller, DeviceFoldChangeRequest(target: .pose(.open), sweepMilliseconds: 0))
        #expect(device.orientationWrites.isEmpty)
        #expect(state.pose == .open)
        await controller.close()
    }

    @Test("A panel that never lights fails with a typed timeout")
    func panelSettleTimeout() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0, innerLights: false)
        let controller = makeController(device) { $0.panelSettleTimeoutNanoseconds = 1_000_000_000 }
        try await ready(controller)
        do {
            _ = try await change(controller, DeviceFoldChangeRequest(target: .pose(.book), sweepMilliseconds: 0))
            Issue.record("A panel that never lights must not produce a state.")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
            #expect(error.details.contains(.init(key: "expectedPanel", value: "inner")))
        }
        await controller.close()
    }

    @Test("Upright opening switches geometry as soon as the inner panel draws, without waiting for Display.active")
    func panelDrawnConfirmsUprightOpen() async throws {
        // Display.active stays on cover (simulating CoreDevice's multi-second lag).
        let device = FakeFoldDevice(clock: clock, angle: 0, innerLights: false, physical: .portrait)
        let controller = makeController(device)
        let (published, publish) = AsyncStream<ScreenGeometry>.makeStream()
        try await controller.observeGeometry { publish.yield($0) }
        var geometries = published.makeAsyncIterator()
        #expect(await geometries.next()?.display?.identifier == 1)

        try await controller.drive(.hinge(degrees: 130))
        await controller.observePanelDrawn(nativePixelSize: try ScreenPixelSize(width: 2007, height: 2853))
        #expect(await geometries.next()?.display?.identifier == 3)
        await controller.close()
    }

    @Test("Held sideways (tent opened to 110°), an inner panel draw does not override the cover report")
    func sidewaysInnerDrawIgnored() async throws {
        // Measured on iPhone Duo: 70°→110° in landscapeLeft briefly draws on the inner
        // panel before keeping the cover lit.
        let device = FakeFoldDevice(clock: clock, angle: 70, innerLights: false, rotation: .rot90, physical: .landscapeLeft)
        let controller = makeController(device)
        try await ready(controller, orientation: .landscapeLeft)

        try await controller.drive(.hinge(degrees: 110))
        await controller.observePanelDrawn(nativePixelSize: try ScreenPixelSize(width: 2007, height: 2853))
        let state = try await run { try await controller.state() }
        #expect(state.displayIdentifier == 1)
        #expect(state.posture == .folded)
        await controller.close()
    }

    /// A slow slider drag keeps the fold moving past the read deadline; the read answers with
    /// the panel the readings point at instead of failing (a failed read retired the Session).
    /// The test is the drag: each poll of the read moves the hinge one degree and lets 15 ms pass,
    /// so the fold never rests for the 50 ms settle window until the 20 s deadline runs out.
    @Test("A read during a drag longer than the read deadline reports the best-known panel")
    func readDuringLongDrag() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0)
        let controller = makeController(device) { $0.readSettleTimeoutNanoseconds = 20_000_000_000 }
        try await ready(controller)
        let clock = clock
        var degrees = 0.0
        let state = try await run({ try await controller.state() }) { sleep in
            guard sleep.isPoll else { return }
            // Never reaches the inner panel's angle.
            degrees = (degrees + 1).truncatingRemainder(dividingBy: 80)
            try await controller.drive(.hinge(degrees: degrees))
            clock.advance(by: 15_000_000)
        }
        #expect(state.displayIdentifier == 1)
        await controller.close()
    }

    @Test("A hinge the guest never reports reaching fails with a typed timeout")
    func hingeReachTimeout() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0, hingeFollows: false)
        let controller = makeController(device) { $0.hingeReachTimeoutNanoseconds = 300_000_000 }
        try await ready(controller)
        do {
            _ = try await change(controller, DeviceFoldChangeRequest(target: .posture(.unfolded), sweepMilliseconds: 0))
            Issue.record("An unconfirmed hinge must not produce a state.")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
            #expect(error.details.contains(.init(key: "targetDegrees", value: "180.0")))
        }
        await controller.close()
    }

    @Test("A device without a hinge refuses reads before subscribing")
    func noHinge() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0, hasHinge: false)
        let controller = makeController(device)
        do {
            _ = try await controller.state()
            Issue.record("A device without a hinge must refuse.")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details == [.init(key: "capability", value: "fold")])
        }
        #expect(device.subscriptions == 0)
        await controller.close()
    }

    @Test("A stream that ended between calls is subscribed again by the next read")
    func monitorResubscribes() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0)
        let controller = makeController(device)
        var signals = try await controller.changes().makeAsyncIterator()
        try await ready(controller)
        device.dropHingeStream()
        // A read that lands before the controller recorded the end sees the old subscription; the
        // end is signalled once it is recorded, and the next read subscribes again.
        var state = try await read(controller)
        while device.subscriptions < 4 {
            guard await signals.next() != nil else { break }
            state = try await read(controller)
        }
        #expect(state.pose == .closed)
        #expect(device.subscriptions == 4)
        await controller.close()
    }

    @Test("A stream lost during a change fails that change with its cause")
    func monitorLostMidChange() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0, dropsStreamsOnHinge: true)
        let controller = makeController(device)
        try await ready(controller)
        do {
            _ = try await change(controller, DeviceFoldChangeRequest(target: .pose(.book), sweepMilliseconds: 0))
            Issue.record("A lost reading must fail the change.")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotReady)
        }
        await controller.close()
    }

    struct ReportedRotation: Sendable, CustomTestStringConvertible {
        let rotation: IOSCoreDeviceDisplayRotation
        let orientation: DevicePhysicalOrientation
        var testDescription: String { "\(rotation) reads \(orientation)" }
    }

    @Test("A new Session reads the orientation from the lit panel's reported rotation", arguments: [
        ReportedRotation(rotation: .rot90, orientation: .portrait),
        ReportedRotation(rotation: .rot0, orientation: .landscapeLeft),
        ReportedRotation(rotation: .rot270, orientation: .portraitUpsideDown),
        ReportedRotation(rotation: .rot180, orientation: .landscapeRight),
    ])
    func readsOrientationFromReport(reported: ReportedRotation) async throws {
        let device = FakeFoldDevice(clock: clock, angle: 180, rotation: reported.rotation)
        let controller = makeController(device)
        let state = try await ready(controller)
        #expect(state.orientation == reported.orientation)
        #expect(state.pose == .open)
        await controller.close()
    }

    @Test("The orientation the Session set wins over an interface locked by the app")
    func commandedOrientationWins() async throws {
        // The inner panel keeps reporting `rot90` (an app locked to its wide interface).
        let device = FakeFoldDevice(clock: clock, angle: 0, rotation: .rot90)
        let controller = makeController(device)
        try await ready(controller)
        let state = try await change(
            controller,
            DeviceFoldChangeRequest(target: .pose(.open), orientation: .landscapeLeft, sweepMilliseconds: 0)
        )
        #expect(state.orientation == .landscapeLeft)
        #expect(state.pose == .open)
        #expect(try await read(controller).pose == .open)
        await controller.close()
    }

    @Test("An orientation set outside Trail (Device Hub) wins, read from the motion state")
    func reportedPhysicalOrientationWins() async throws {
        // Device Hub turned the device while the app keeps its portrait interface (`rot90`).
        let device = FakeFoldDevice(clock: clock, angle: 180, rotation: .rot90, physical: .portrait)
        let controller = makeController(device)
        var signals = try await controller.changes().makeAsyncIterator()
        #expect(try await ready(controller).orientation == .portrait)
        device.turnPhysically(.landscapeLeft)
        // The motion reading signals once the controller took it in: read again on each signal.
        var state = try await read(controller)
        while state.orientation != .landscapeLeft {
            guard await signals.next() != nil else { break }
            state = try await read(controller)
        }
        #expect(state.orientation == .landscapeLeft)
        #expect(state.pose == .open)
        await controller.close()
    }

    @Test("An orientation the Session sets wins until the lagging motion state confirms it")
    func setOrientationWinsOverStaleMotionState() async throws {
        // The guest still reports portrait right after the pose turned the device. The cover
        // reports `rot90` (landscape) so the motion state's portrait is told from the panel's.
        let device = FakeFoldDevice(clock: clock, angle: 0, rotation: .rot90, physical: .portrait, motionFollows: false)
        let controller = makeController(device, orientationConfirmSeconds: 0.2)
        try await ready(controller, orientation: .portrait)
        let state = try await change(controller, DeviceFoldChangeRequest(target: .pose(.tent), sweepMilliseconds: 0))
        #expect(state.orientation == .landscapeLeft)
        #expect(state.pose == .tent)
        // Never confirmed: past the deadline the reading wins again. The Session's confirm timer
        // is the one sleeper left; it fires with the deadline.
        await clock.waitForPendingSleeps(1)
        clock.advance(by: 300_000_000)
        #expect(try await read(controller).orientation == .portrait)
        // Confirmed: the reading and the set agree.
        var signals = try await controller.changes().makeAsyncIterator()
        device.turnPhysically(.landscapeLeft)
        var confirmed = try await read(controller)
        while confirmed.orientation != .landscapeLeft {
            guard await signals.next() != nil else { break }
            confirmed = try await read(controller)
        }
        #expect(confirmed.orientation == .landscapeLeft)
        await controller.close()
    }

    @Test("Each panel's reported rotation stands for one device orientation")
    func rotationMapping() {
        func orientation(_ rotation: IOSCoreDeviceDisplayRotation, _ panel: IOSFoldPanel) -> DevicePhysicalOrientation {
            IOSHostFoldController.deviceOrientation(for: rotation, on: panel)
        }
        // Measured live (Xcode 27.2).
        #expect(orientation(.rot0, .cover) == .portrait)
        #expect(orientation(.rot90, .cover) == .landscapeLeft)
        #expect(orientation(.rot90, .inner) == .portrait)
        #expect(orientation(.rot0, .inner) == .landscapeLeft)
        // By order.
        #expect(orientation(.rot180, .cover) == .portraitUpsideDown)
        #expect(orientation(.rot270, .cover) == .landscapeRight)
        #expect(orientation(.rot270, .inner) == .portraitUpsideDown)
        #expect(orientation(.rot180, .inner) == .landscapeRight)
    }

    @Test("A new Session reads the tent from the cover's rotation")
    func readsTentFromCover() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 50, rotation: .rot90)
        let controller = makeController(device)
        let state = try await ready(controller)
        #expect(state.posture == .folded)
        #expect(state.orientation == .landscapeLeft)
        #expect(state.pose == .tent)
        await controller.close()
    }

    @Test("The lit panel's geometry joins its declared shape with the reported rotation")
    func litPanelGeometry() async throws {
        // (angle, rotation) → (screen, upright size, content rotation)
        let cases: [(Double, IOSCoreDeviceDisplayRotation, Int, Int, Int, Int)] = [
            (0, .rot0, 1, 1398, 2034, 0),     // closed: cover upright
            (70, .rot90, 1, 2034, 1398, 1),   // tent: cover in landscape
            (130, .rot90, 3, 2853, 2007, 1),  // book: inner wide (measured)
            (180, .rot0, 3, 2007, 2853, 0),   // open tall: inner tall (measured)
        ]
        for (angle, rotation, screen, width, height, turns) in cases {
            let device = FakeFoldDevice(clock: clock, angle: angle, rotation: rotation)
            let controller = makeController(device)
            let geometry = try await run { try await controller.screenGeometry() }
            let display = try #require(geometry.display)
            #expect(display.identifier == screen)
            #expect(display.panelCount == 2)
            #expect(display.posture == (screen == 1 ? .folded : .unfolded))
            #expect(display.contentRotation == turns)
            #expect(geometry.pixelSize == (try ScreenPixelSize(width: width, height: height)))
            #expect(geometry.viewportInScreenPoints.width == Double(width) / 3)
            #expect(geometry.scale == 3)
            await controller.close()
        }
    }

    @Test("Every settled change of panel or rotation is pushed once, the current one first")
    func geometryObserver() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 130, rotation: .rot90)
        let controller = makeController(device)
        let (published, publish) = AsyncStream<ScreenGeometry>.makeStream()
        try await controller.observeGeometry { publish.yield($0) }
        var geometries = published.makeAsyncIterator()
        #expect(await geometries.next()?.display?.contentRotation == 1)

        device.rotate(.rot0)
        #expect(await geometries.next()?.display?.contentRotation == 0)

        // The observer re-checks a moving panel once its settle window has passed: that is a
        // sleep of its own, so here every sleep is answered, not only the polls.
        let clock = clock
        _ = try await run({
            try await controller.change(DeviceFoldChangeRequest(target: .posture(.folded), sweepMilliseconds: 0))
        }) { clock.advance(to: $0.deadline) }
        #expect(await geometries.next()?.display?.identifier == 1)
        // The same rotation again changes nothing: the next push is the marker rotation after it.
        device.rotate(.rot0)
        device.rotate(.rot90)
        let marker = await geometries.next()
        #expect(marker?.display?.contentRotation == 1)
        #expect(marker?.display?.identifier == 1)
        await controller.close()
    }

    @Test("The first geometry read waits for the guest's first display report")
    func geometryWaitsForFirstReport() async throws {
        // Right after boot: the hinge settles the cover before any display report arrives.
        let device = FakeFoldDevice(clock: clock, angle: 0, reportsOnSubscribe: false)
        let controller = makeController(device)
        let read = Task { try await controller.screenGeometry() }
        // The read is polling for the report.
        await clock.waitForPendingSleeps(1)
        device.publishReport()
        let geometry = try await run { try await read.value }
        #expect(geometry.display?.identifier == 1)
        await controller.close()
    }

    @Test("A guest that never reports its displays fails the read as not ready")
    func geometryWithoutReportIsNotReady() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0, reportsOnSubscribe: false)
        let controller = makeController(device) { $0.readSettleTimeoutNanoseconds = 10_000_000_000 }
        await #expect {
            _ = try await self.run { try await controller.screenGeometry() }
        } throws: { error in
            (error as? TrailError)?.code == .deviceNotReady
        }
        await controller.close()
    }

    /// The device sends the physical orientation (`portrait`) over a panel whose rotation reads
    /// landscape, so a read that shows `portrait` has taken the motion state in too.
    @Test("The change signal follows the CoreDevice readings and this Session's changes, and ends on close")
    func changeSignal() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 130, rotation: .rot0, physical: .portrait)
        let controller = makeController(device)
        try await ready(controller, orientation: .portrait)
        // Every reading of the first subscription is in: a new signal stream holds nothing from before.
        var signals = try await controller.changes().makeAsyncIterator()

        device.rotate(.rot90)
        #expect(await signals.next() != nil)

        device.turnPhysically(.landscapeLeft)
        #expect(await signals.next() != nil)

        try await controller.drive(.hinge(degrees: 120))
        #expect(await signals.next() != nil)

        await controller.close()
        // Whatever the last change still had queued, the stream ends.
        while await signals.next() != nil {}
    }

    /// Runs on the real clock, on purpose. The claim is a negative one: a re-subscription's first
    /// readings send no signal. The signal stream keeps only the newest pending `Void`, so there is
    /// no event to prove "nothing arrived" (no count, no payload, no way to probe an empty buffer),
    /// and the fake clock cannot give the scheduler the chance a real wait does. The waits keep the
    /// short real timeouts this test always had (about a second in all).
    @Test("A re-subscription's first readings are not a change; repeated stream ends back off")
    func changeSignalAfterStreamEnds() async throws {
        let device = FakeFoldDevice(angle: 130, rotation: .rot90, physical: .portrait)
        let controller = IOSHostFoldController(
            hardware: device,
            policy: IOSLitPanelSettle.Policy(settleSeconds: 0.05),
            timing: IOSHostFoldController.Timing(
                readSettleTimeoutNanoseconds: 1_000_000_000,
                pollNanoseconds: 5_000_000,
                monitorEndBackoffNanoseconds: 300_000_000
            )
        )
        let count = Mutex(0)
        let changes = try await controller.changes()
        let counting = Task {
            for await _ in changes { count.withLock { $0 += 1 } }
        }
        defer { counting.cancel() }
        func signals() -> Int { count.withLock { $0 } }
        func eventually(_ condition: () -> Bool) async throws {
            for _ in 0 ..< 400 where !condition() {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            #expect(condition())
        }
        _ = try await controller.state()
        try await Task.sleep(nanoseconds: 100_000_000)

        // The first end signals at once; the read it asks for subscribes again, and the current
        // readings that subscription sends first are not a change.
        var seen = signals()
        device.dropStreams()
        try await eventually { signals() > seen }
        try await Task.sleep(nanoseconds: 50_000_000)
        seen = signals()
        _ = try await controller.state()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(signals() == seen)

        // Ended again with no fresh reading in between: the signal waits the backoff.
        seen = signals()
        device.dropStreams()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(signals() == seen)
        try await eventually { signals() == seen + 1 }

        // A fresh reading is a change again (and resets the backoff).
        _ = try await controller.state()
        try await Task.sleep(nanoseconds: 100_000_000)
        seen = signals()
        device.rotate(.rot0)
        try await eventually { signals() > seen }
        await controller.close()
    }

    @Test("A close while the change signal is opening ends that signal instead of leaking it")
    func changeSignalRacingClose() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0, capabilitiesDelayNanoseconds: 100_000_000)
        let controller = makeController(device)
        let opening = Task { try await controller.changes() }
        // The capability query is in flight when the Session closes.
        await clock.waitForPendingSleeps(1)
        await controller.close()
        clock.advance(by: 100_000_000)
        do {
            let changes = try await opening.value
            // Finished on the spot: iterating it ends.
            for await _ in changes {}
        } catch let error as TrailError {
            #expect(error.code == .runnerUnavailable)
        }
        // Nothing subscribed on the closed hardware.
        #expect(device.subscriptions == 0)
    }

    @Test("A device without a hinge has no change signal")
    func changeSignalWithoutHinge() async throws {
        let device = FakeFoldDevice(clock: clock, angle: 0, hasHinge: false)
        let controller = makeController(device)
        await #expect(throws: TrailError.self) { _ = try await controller.changes() }
        await controller.close()
    }

    @Test("Only orientations the picker knows are sent")
    func orientationControl() throws {
        #expect(try IOSHostFoldController.control(for: .landscapeLeft) == .landscapeLeft)
        #expect(try IOSHostFoldController.control(for: .portraitUpsideDown) == .portraitUpsideDown)
        #expect(throws: TrailError.self) { try IOSHostFoldController.control(for: .faceUp) }
    }

    // MARK: Driving the virtual clock

    /// Runs `operation` while the test answers the sleeps it asks for. By default that is the
    /// controller's own poll and sweep frame (5 ms): each one is an event, the clock moves to its
    /// deadline and the operation goes on; longer sleeps (settle re-check, confirm timer, backoff)
    /// stay with the test. `answer` replaces that rule. Nothing spins: between sleeps this waits.
    private func run<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T,
        answering answer: ((TestClock.Sleep) async throws -> Void)? = nil
    ) async throws -> T {
        let clock = clock
        let sleeps = clock.sleeps()
        let work = Task {
            defer { clock.stopListening() }
            return try await operation()
        }
        for await sleep in sleeps {
            if let answer {
                try await answer(sleep)
            } else if sleep.isPoll {
                clock.advance(to: sleep.deadline)
            }
        }
        return try await work.value
    }

    private func read(_ controller: IOSHostFoldController) async throws -> DeviceFoldState {
        try await run { try await controller.state() }
    }

    private func change(
        _ controller: IOSHostFoldController,
        _ request: DeviceFoldChangeRequest
    ) async throws -> DeviceFoldState {
        try await run { try await controller.change(request) }
    }

    /// Returns once the hinge reading, the display report (and the motion state, when `orientation`
    /// names the one it sends) of the first subscription are in, so a read or change starts from
    /// known readings instead of racing them. The hinge and the display report tell the two apart
    /// by what they change in a read; the signals only wake the check up.
    @discardableResult
    private func ready(
        _ controller: IOSHostFoldController,
        orientation: DevicePhysicalOrientation? = nil
    ) async throws -> DeviceFoldState {
        var signals = try await controller.changes().makeAsyncIterator()
        while true {
            let state = try await read(controller)
            let oriented = orientation.map { state.orientation == $0 } ?? (state.orientation != nil)
            if state.hingeAngleDegrees != nil, oriented { break }
            guard await signals.next() != nil else { break }
        }
        _ = try await run { try await controller.screenGeometry() }
        return try await read(controller)
    }

    /// Timeouts are generous (virtual) so a reading that arrives a few scheduler turns late is
    /// never mistaken for a timeout; the tests that expect one shorten it through `adjust`.
    private func makeController(
        _ device: FakeFoldDevice,
        orientationConfirmSeconds: TimeInterval = 3,
        adjust: (inout IOSHostFoldController.Timing) -> Void = { _ in }
    ) -> IOSHostFoldController {
        var timing = IOSHostFoldController.Timing()
        timing.readSettleTimeoutNanoseconds = 60_000_000_000
        timing.hingeReachTimeoutNanoseconds = 60_000_000_000
        timing.panelSettleTimeoutNanoseconds = 60_000_000_000
        timing.pollNanoseconds = TestClock.Sleep.pollNanoseconds
        timing.sweepFrameNanoseconds = TestClock.Sleep.pollNanoseconds
        timing.orientationConfirmSeconds = orientationConfirmSeconds
        adjust(&timing)
        let clock = clock
        return IOSHostFoldController(
            hardware: device,
            policy: IOSLitPanelSettle.Policy(settleSeconds: 0.05),
            timing: timing,
            now: { Double(clock.now()) / 1_000_000_000 },
            clock: clock
        )
    }
}

/// A virtual clock: a `FakeRuntimeClock` that also reports every sleep to whoever listens, so a
/// test waits for the next sleep (an event) instead of looking for one. Sleeps asked before the
/// listener arrived are reported to it at once.
private final class TestClock: RuntimeClock, Sendable {
    struct Sleep: Sendable {
        /// The controller's poll and sweep frame, in nanoseconds.
        static let pollNanoseconds: UInt64 = 5_000_000
        let deadline: UInt64
        let duration: UInt64
        var isPoll: Bool { duration <= Self.pollNanoseconds }
    }

    private struct State {
        var nextID: UInt64 = 0
        var pending: [UInt64: Sleep] = [:]
        var listener: AsyncStream<Sleep>.Continuation?
    }

    private let virtual: FakeRuntimeClock
    private let state = Mutex(State())

    init(now: UInt64) {
        virtual = FakeRuntimeClock(now: now)
    }

    func now() -> UInt64 { virtual.now() }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        let now = virtual.now()
        let sleep = Sleep(deadline: deadline, duration: deadline > now ? deadline - now : 0)
        let id = state.withLock { state -> UInt64 in
            state.nextID += 1
            state.pending[state.nextID] = sleep
            state.listener?.yield(sleep)
            return state.nextID
        }
        defer { state.withLock { _ = $0.pending.removeValue(forKey: id) } }
        try await virtual.sleep(untilMonotonicNanoseconds: deadline)
    }

    /// The sleeps from now on, the ones still pending first; ends at `stopListening()`.
    func sleeps() -> AsyncStream<Sleep> {
        let (stream, continuation) = AsyncStream<Sleep>.makeStream()
        state.withLock { state in
            state.listener = continuation
            state.pending.values.forEach { continuation.yield($0) }
        }
        return stream
    }

    func stopListening() {
        state.withLock { state in
            state.listener?.finish()
            state.listener = nil
        }
    }

    func advance(by nanoseconds: UInt64) { virtual.advance(by: nanoseconds) }
    func advance(to deadline: UInt64) { virtual.advance(to: deadline) }
    func waitForPendingSleeps(_ count: Int) async { await virtual.waitForPendingSleeps(count) }
}

/// An iPhone Duo in-process: the hinge follows each report, the cover lights at or below 45° and
/// the inner panel at or above 90° (hysteresis in between), and every change is pushed.
private final class FakeFoldDevice: IOSFoldHardware {
    /// Stamps every sample (the controller compares them with its own `now`) and times the
    /// capability query.
    private let clock: any RuntimeClock
    /// The host uptime the controller reads: the virtual clock's, or the real one when the test
    /// runs on the real clock.
    private func uptime() -> TimeInterval {
        clock is TestClock ? Double(clock.now()) / 1_000_000_000 : ProcessInfo.processInfo.systemUptime
    }
    private struct State {
        var angle: Double
        var lit: IOSFoldPanel
        var hingeWrites: [Double] = []
        var orientationWrites: [IOSVirtualMachineOrientation] = []
        var hinge: [AsyncThrowingStream<IOSHingeAngleSample, any Error>.Continuation] = []
        var reports: [AsyncThrowingStream<IOSCoreDeviceDisplayReport, any Error>.Continuation] = []
        /// Nil: the motion provider reports nothing (as before Trail read it).
        var physical: DevicePhysicalOrientation?
        var motion: [AsyncThrowingStream<IOSDeviceMotionStateSample, any Error>.Continuation] = []
        var subscriptions = 0
        var closed = false
    }

    private let state: Mutex<State>
    private let hasHinge: Bool
    private let hingeFollows: Bool
    private let innerLights: Bool
    private let dropsStreamsOnHinge: Bool
    /// False: the motion state does not follow an orientation set (the guest lags).
    private let motionFollows: Bool
    /// False: a new display subscription gets no current report (right after boot).
    private let reportsOnSubscribe: Bool
    /// How long the capability query takes (a slow CoreDevice), so a close can land during it.
    private let capabilitiesDelayNanoseconds: UInt64
    private let rotation: Mutex<IOSCoreDeviceDisplayRotation>

    init(
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        angle: Double,
        hasHinge: Bool = true,
        hingeFollows: Bool = true,
        innerLights: Bool = true,
        dropsStreamsOnHinge: Bool = false,
        rotation: IOSCoreDeviceDisplayRotation = .rot0,
        physical: DevicePhysicalOrientation? = nil,
        motionFollows: Bool = true,
        reportsOnSubscribe: Bool = true,
        capabilitiesDelayNanoseconds: UInt64 = 0
    ) {
        self.clock = clock
        self.capabilitiesDelayNanoseconds = capabilitiesDelayNanoseconds
        self.motionFollows = motionFollows
        self.reportsOnSubscribe = reportsOnSubscribe
        self.rotation = Mutex(rotation)
        state = Mutex(State(angle: angle, lit: angle >= 90 && innerLights ? .inner : .cover, physical: physical))
        self.hasHinge = hasHinge
        self.hingeFollows = hingeFollows
        self.innerLights = innerLights
        self.dropsStreamsOnHinge = dropsStreamsOnHinge
    }

    var hingeWrites: [Double] { state.withLock { $0.hingeWrites } }
    var orientationWrites: [IOSVirtualMachineOrientation] { state.withLock { $0.orientationWrites } }
    var subscriptions: Int { state.withLock { $0.subscriptions } }
    var isClosed: Bool { state.withLock { $0.closed } }

    func motionCapabilities() async throws -> IOSCoreDeviceMotionCapabilities {
        if capabilitiesDelayNanoseconds > 0 {
            try await clock.sleep(untilMonotonicNanoseconds: clock.now() + capabilitiesDelayNanoseconds)
        }
        return IOSCoreDeviceMotionCapabilities(hingeAngle: hasHinge, deviceMotionState: true)
    }

    func hingeAngles() -> AsyncThrowingStream<IOSHingeAngleSample, any Error> {
        let (stream, continuation) = AsyncThrowingStream<IOSHingeAngleSample, any Error>.makeStream()
        let angle = state.withLock { current in
            current.subscriptions += 1
            current.hinge.append(continuation)
            return current.angle
        }
        continuation.yield(sample(angle))
        return stream
    }

    func displayReports() -> AsyncThrowingStream<IOSCoreDeviceDisplayReport, any Error> {
        let (stream, continuation) = AsyncThrowingStream<IOSCoreDeviceDisplayReport, any Error>.makeStream()
        let lit = state.withLock { current in
            current.subscriptions += 1
            current.reports.append(continuation)
            return current.lit
        }
        if reportsOnSubscribe { continuation.yield(report(lit)) }
        return stream
    }

    /// The guest's first display report, late.
    func publishReport() {
        let (reports, lit) = state.withLock { ($0.reports, $0.lit) }
        reports.forEach { $0.yield(report(lit)) }
    }

    func deviceMotionStates() -> AsyncThrowingStream<IOSDeviceMotionStateSample, any Error> {
        let (stream, continuation) = AsyncThrowingStream<IOSDeviceMotionStateSample, any Error>.makeStream()
        let physical = state.withLock { current in
            current.motion.append(continuation)
            return current.physical
        }
        if let physical { continuation.yield(motionSample(physical)) }
        return stream
    }

    /// Device Hub's orientation picker: the motion provider pushes the new orientation.
    func turnPhysically(_ orientation: DevicePhysicalOrientation) {
        let motion = state.withLock { current in
            current.physical = orientation
            return current.motion
        }
        motion.forEach { $0.yield(motionSample(orientation)) }
    }

    func apply(_ control: IOSVirtualMachineControl) async throws {
        switch control {
        case let .hinge(degrees):
            if dropsStreamsOnHinge {
                dropStreams(throwing: TrailError(
                    code: .deviceNotReady,
                    message: "The iOS Simulator CoreDevice stream ended unexpectedly.",
                    retryable: true
                ))
                return
            }
            typealias Pushes = (
                hinge: [AsyncThrowingStream<IOSHingeAngleSample, any Error>.Continuation],
                reports: [AsyncThrowingStream<IOSCoreDeviceDisplayReport, any Error>.Continuation],
                lit: IOSFoldPanel?
            )
            let (hinge, reports, lit) = state.withLock { current -> Pushes in
                current.hingeWrites.append(degrees)
                guard hingeFollows else { return ([], [], nil) }
                current.angle = degrees
                var changed: IOSFoldPanel?
                if degrees <= 45, current.lit != .cover {
                    current.lit = .cover
                    changed = .cover
                } else if degrees >= 90, innerLights, current.lit != .inner {
                    current.lit = .inner
                    changed = .inner
                }
                return (current.hinge, changed == nil ? [] : current.reports, changed)
            }
            hinge.forEach { $0.yield(sample(degrees)) }
            if let lit { reports.forEach { $0.yield(report(lit)) } }
        case let .orientation(orientation):
            let (motion, physical) = state.withLock { current in
                current.orientationWrites.append(orientation)
                guard current.physical != nil, motionFollows else { return ([AsyncThrowingStream<IOSDeviceMotionStateSample, any Error>.Continuation](), DevicePhysicalOrientation?.none) }
                let physical = Self.physical(orientation)
                current.physical = physical
                return (current.motion, physical)
            }
            if let physical { motion.forEach { $0.yield(motionSample(physical)) } }
        }
    }

    var screenMap: IOSCoreDeviceScreenMap? {
        .init(
            screenIDsByName: ["LCD": 1, "LCD-1": 3],
            integratedPanels: [
                1: try! .init(
                    screenID: 1,
                    nativePixelSize: ScreenPixelSize(width: 1398, height: 2034),
                    scale: 3,
                    nativeQuarterTurns: 0
                ),
                3: try! .init(
                    screenID: 3,
                    nativePixelSize: ScreenPixelSize(width: 2007, height: 2853),
                    scale: 3,
                    nativeQuarterTurns: 1
                ),
            ]
        )
    }

    /// The interface turns on the lit panel; the guest pushes a new report.
    func rotate(_ next: IOSCoreDeviceDisplayRotation) {
        rotation.withLock { $0 = next }
        let (reports, lit) = state.withLock { ($0.reports, $0.lit) }
        reports.forEach { $0.yield(report(lit)) }
    }

    func dropStreams(throwing error: (any Error)? = nil) {
        let (hinge, reports, motion) = state.withLock { current in
            defer {
                current.hinge = []
                current.reports = []
                current.motion = []
            }
            return (current.hinge, current.reports, current.motion)
        }
        hinge.forEach { $0.finish(throwing: error) }
        reports.forEach { $0.finish(throwing: error) }
        motion.forEach { $0.finish(throwing: error) }
    }

    /// Ends only the hinge reading: the controller sees exactly one stream end.
    func dropHingeStream() {
        let hinge = state.withLock { current in
            defer { current.hinge = [] }
            return current.hinge
        }
        hinge.forEach { $0.finish() }
    }

    func close() {
        state.withLock { $0.closed = true }
        dropStreams()
    }

    private func motionSample(_ orientation: DevicePhysicalOrientation) -> IOSDeviceMotionStateSample {
        IOSDeviceMotionStateSample(
            orientation: orientation,
            nonFlatOrientation: orientation,
            orientationLocked: false,
            uptime: uptime()
        )
    }

    private static func physical(_ orientation: IOSVirtualMachineOrientation) -> DevicePhysicalOrientation {
        switch orientation {
        case .portrait: .portrait
        case .portraitUpsideDown: .portraitUpsideDown
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        }
    }

    private func sample(_ degrees: Double) -> IOSHingeAngleSample {
        IOSHingeAngleSample(degrees: degrees, uptime: uptime())
    }

    private func report(_ lit: IOSFoldPanel) -> IOSCoreDeviceDisplayReport {
        IOSCoreDeviceDisplayReport(displays: [IOSFoldPanel.cover, .inner].map { role in
            IOSCoreDeviceDisplay(
                uniqueID: role.rawValue,
                name: role == .cover ? "LCD" : "LCD-1",
                screenID: IOSFoldPanelLayout.iPhoneDuo.screenID(of: role),
                isActive: role == lit,
                backlight: .activeOn,
                isPrimary: role == .cover,
                isIntegrated: true,
                bounds: CGRect(x: 0, y: 0, width: 1398, height: 2034),
                pointScale: 3,
                rotation: rotation.withLock { $0 }
            )
        })
    }
}
