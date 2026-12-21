import CoreGraphics
import Foundation
import Testing
import TrailClient
import TrailMedia
@testable import TrailMirror

@MainActor
@Suite("Fold device driver")
struct FoldDeviceDriverTests {
    @Test("A model that failed to load while the device was stopped loads again when the device goes live")
    func modelRetriesWhenDeviceLeavesOfflineRest() async {
        // Regression test: a foldable shown before it boots stayed 2D until the app reopened.
        let loads = LoadCounter()
        let mirror = FoldMirrorController(
            stream: MirrorStreamSession(deviceID: "ios:duo", host: NoStreamHost()),
            modelSource: { _, _, _ in
                loads.count += 1
                throw NotStartedError()
            }
        )
        mirror.activate(model: .iPhoneDuo, deviceID: "ios:duo", showsCachedPose: false)
        mirror.restOffline(panel: .cover)
        #expect(await eventually { loads.count == 1 })

        mirror.endOfflineRest()

        #expect(await eventually { loads.count == 2 })

        // Already out of the rest: a second call does not load again.
        mirror.endOfflineRest()
        await Task.yield()
        #expect(loads.count == 2)
    }

    @Test("A pose shows on the click, then its reading, then continues to its tuned hinge")
    func optimisticPose() async throws {
        let rig = Rig()
        await rig.service.setReading(MirrorDeviceFold(pose: .closed, panel: .cover, hingeAngleDegrees: 0))
        // The daemon's preset leaves the laptop at 100°; the laptop is tuned to 110°.
        await rig.service.setPoseResult(MirrorDeviceFold(pose: .laptop, panel: .inner, hingeAngleDegrees: 100))
        rig.start()
        #expect(await eventually { rig.driver.fold?.pose == .closed })

        rig.driver.setPose(.laptop)
        // Before the daemon answers, the model starts toward the pose's tuned rest.
        #expect(rig.driver.fold == MirrorDeviceFold(
            pose: .laptop,
            panel: .inner,
            hingeAngleDegrees: 110,
            physicalOrientation: FoldPoseName.laptop.presetOrientation
        ))
        #expect(rig.host.operations == 1)
        #expect(await eventually { rig.host.operationTask == nil })
        #expect(await rig.service.requestedPoses() == [.laptop])
        // The reading corrects it, and the hinge is driven on to the tuned angle.
        #expect(await eventually { rig.commands.values.contains(.hinge(degrees: 110)) })
        #expect(await eventually { rig.driver.fold?.hingeAngleDegrees == 110 && rig.driver.hingeDriveAngle == nil })
        await rig.driver.stop()
    }

    @Test("A pose without its own orientation keeps the device as it is held")
    func poseKeepsHeldOrientation() async throws {
        let rig = Rig()
        await rig.service.setReading(MirrorDeviceFold(
            pose: .closed, panel: .cover, hingeAngleDegrees: 0, physicalOrientation: "landscapeLeft"
        ))
        rig.start()
        #expect(await eventually { rig.driver.fold?.pose == .closed })
        rig.driver.setPose(.book)
        #expect(rig.driver.fold?.physicalOrientation == "landscapeLeft")
        #expect(await eventually { rig.host.operationTask == nil })
        #expect(rig.driver.fold?.physicalOrientation == "landscapeLeft")
        await rig.driver.stop()
    }

    @Test("The poses offered are the ones the daemon says the device can hold")
    func supportedPosesFollowReadings() async throws {
        let rig = Rig()
        await rig.service.setReading(MirrorDeviceFold(
            pose: .closed, panel: .cover, hingeAngleDegrees: 0,
            supportedPoses: [.closed, .laptop, .book, .open]
        ))
        rig.start()
        #expect(await eventually { rig.driver.supportedPoses == [.closed, .laptop, .book, .open] })
        // A fold the driver predicts itself carries no list: the last one read stays.
        rig.driver.setPose(.book)
        #expect(rig.driver.supportedPoses == [.closed, .laptop, .book, .open])
        await rig.driver.stop()
    }

    @Test("A change never reached fails and the fold is read again")
    func failedPoseReadsBack() async throws {
        let rig = Rig()
        await rig.service.setReading(MirrorDeviceFold(pose: .closed, panel: .cover, hingeAngleDegrees: 0))
        rig.start()
        #expect(await eventually { rig.driver.fold?.pose == .closed })
        await rig.service.failNextPose()

        rig.driver.setPose(.tent)
        #expect(rig.driver.fold?.pose == .tent)
        #expect(await eventually { rig.host.operationTask == nil })
        #expect(rig.host.failures == ["timeout"])
        // The failed change does not trust its own preview.
        #expect(await eventually { rig.driver.fold?.pose == .closed })
        await rig.driver.stop()
    }

    @Test("A hinge drive sends the latest angle, reads back once and keeps the driven angle")
    func angleDrive() async throws {
        let rig = Rig()
        await rig.service.setReading(MirrorDeviceFold(pose: .open, panel: .inner, hingeAngleDegrees: 180))
        rig.start()
        #expect(await eventually { rig.driver.fold?.pose == .open })
        let readsBefore = await rig.service.foldReads()
        for step in 0 ..< 20 {
            rig.driver.driveHinge(to: 180 - Double(step))
            for _ in 0 ..< 10 { await Task.yield() }
        }
        #expect(await rig.service.foldReads() == readsBefore)
        #expect(rig.driver.hingeDriveAngle == 161)
        #expect(!rig.driver.acceptsFoldReading)
        rig.driver.endHingeDrive()
        #expect(await eventually { rig.driver.hingeDriveAngle == nil })
        #expect(rig.commands.values.last == .hinge(degrees: 161))
        #expect(await eventually { await rig.service.foldReads() == readsBefore + 1 })
        // The guest still reads 180° within its lag: the driven angle stays, without a pose.
        for _ in 0 ..< 20 { await Task.yield() }
        #expect(rig.driver.fold?.hingeAngleDegrees == 161)
        #expect(rig.driver.fold?.pose == nil)
        await rig.driver.stop()
    }

    @Test("A flick toward shut lets go into a coast that ends shut")
    func coastAfterFlick() async throws {
        let rig = Rig(uptime: 0.1)
        await rig.service.setReading(MirrorDeviceFold(pose: nil, panel: .inner, hingeAngleDegrees: 60))
        rig.start()
        #expect(await eventually { rig.driver.fold?.hingeAngleDegrees == 60 })
        rig.driver.dragHinge(to: 60, at: 0)
        rig.driver.dragHinge(to: 40, at: 0.05)
        rig.driver.dragHinge(to: 35, at: 0.1)
        rig.driver.endEdgeDrag()
        #expect(rig.driver.isCoasting)
        #expect(await eventually { !rig.driver.isCoasting && rig.driver.hingeDriveAngle == nil })
        #expect(await eventually { rig.commands.values.last == .hinge(degrees: 0) })
        #expect(rig.driver.fold?.hingeAngleDegrees == 0)
        await rig.driver.stop()
    }

    @Test("A slow release between the ends stays where it was let go")
    func slowReleaseStays() async throws {
        let rig = Rig(uptime: 1)
        await rig.service.setReading(MirrorDeviceFold(pose: nil, panel: .inner, hingeAngleDegrees: 90))
        rig.start()
        #expect(await eventually { rig.driver.fold?.hingeAngleDegrees == 90 })
        rig.driver.dragHinge(to: 90, at: 0.9)
        rig.driver.dragHinge(to: 89, at: 1)
        rig.driver.endEdgeDrag()
        #expect(!rig.driver.isCoasting)
        #expect(await eventually { rig.driver.hingeDriveAngle == nil })
        #expect(rig.driver.fold?.hingeAngleDegrees == 89)
        await rig.driver.stop()
    }

    @Test("The rotate buttons hold the device in the next orientation until the geometry tells")
    func rotateDrivesOrientation() async throws {
        let rig = Rig()
        await rig.service.setReading(MirrorDeviceFold(
            pose: .open, panel: .inner, hingeAngleDegrees: 180, physicalOrientation: "portrait"
        ))
        rig.start()
        #expect(await eventually { rig.driver.fold?.physicalOrientation == "portrait" })
        rig.driver.rotateDevice(clockwise: true)
        #expect(rig.driver.heldOrientation == .landscapeRight)
        #expect(rig.driver.fold?.physicalOrientation == "landscapeRight")
        #expect(rig.driver.fold?.pose == nil)
        #expect(await eventually { rig.commands.values == [.orientation(.landscapeRight)] })
        rig.driver.rotateDevice(clockwise: false)
        #expect(rig.driver.heldOrientation == .portrait)
        // The geometry reporting the turn ends the hold.
        rig.driver.geometryChanged(Rig.geometry(physicalOrientation: "portrait"))
        #expect(rig.driver.heldOrientation == nil)
        await rig.driver.stop()
    }

    @Test("A refused turn restores the observed orientation and reports the error")
    func refusedTurnRestoresOrientation() async throws {
        let rig = Rig()
        await rig.service.setReading(MirrorDeviceFold(
            pose: .open, panel: .inner, hingeAngleDegrees: 180, physicalOrientation: "portrait"
        ))
        await rig.service.refuseNextTurn()
        rig.start()
        rig.driver.geometryChanged(Rig.geometry(physicalOrientation: "portrait"))
        #expect(await eventually { rig.driver.fold?.physicalOrientation == "portrait" })

        rig.driver.driveOrientation(to: .landscapeRight)
        #expect(rig.driver.heldOrientation == .landscapeRight)
        #expect(await eventually { rig.host.refusedTurns == [.landscapeRight] })
        #expect(rig.host.failures == ["timeout"])
        #expect(rig.driver.heldOrientation == nil)
        #expect(rig.driver.fold?.physicalOrientation == "portrait")
        await rig.driver.stop()
    }

    @Test("A device the client cannot turn is never sent a turn")
    func rotateNeedsPlatform() async throws {
        let rig = Rig()
        rig.host.canRotate = false
        rig.start()
        rig.driver.rotateDevice(clockwise: true)
        for _ in 0 ..< 20 { await Task.yield() }
        #expect(rig.commands.values.isEmpty)
        #expect(rig.driver.heldOrientation == nil)
        await rig.driver.stop()
    }

    @Test("The watch reads only while shown, ready and with nothing in flight")
    func watchGates() async throws {
        // The test fires the watch's ticks: on a timer, a tick could start a read between two
        // checks of the gates and make them look closed (or open) for the wrong reason.
        let rig = Rig(ticked: true)
        let ticks = try #require(rig.ticks)
        await rig.service.setReading(MirrorDeviceFold(pose: .book, panel: .inner, hingeAngleDegrees: 130))
        rig.start()
        #expect(await eventually { rig.driver.fold?.pose == .book })
        #expect(rig.driver.acceptsFoldReading)
        // It follows a change made elsewhere.
        await rig.service.setReading(MirrorDeviceFold(pose: .laptop, panel: .inner, hingeAngleDegrees: 110))
        await ticks.fire()
        #expect(await eventually { rig.driver.fold?.pose == .laptop })

        // A tick that passes the gates starts its read before the watch waits for the next one;
        // by the time the tick returns, that read is still in flight or already counted.
        func tickStartsRead() async -> Bool {
            let reads = await rig.service.foldReads()
            await ticks.fire()
            if rig.driver.isReadingFold { return true }
            return await rig.service.foldReads() > reads
        }
        let readsBefore = await rig.service.foldReads()
        rig.host.isOperationInFlight = true
        #expect(!rig.driver.acceptsFoldReading)
        #expect(!(await tickStartsRead()), "during an operation")
        rig.host.isOperationInFlight = false
        rig.driver.isActive = false
        #expect(!(await tickStartsRead()), "while hidden")
        rig.driver.isActive = true
        rig.host.acceptsFoldInput = false
        #expect(!(await tickStartsRead()), "before readiness")
        #expect(await rig.service.foldReads() == readsBefore)
        rig.host.acceptsFoldInput = true
        // The read may already be over when the tick returns: count it instead.
        await ticks.fire()
        #expect(await eventually { await rig.service.foldReads() == readsBefore + 1 })
        await rig.driver.stop()
    }

    @Test("A tick that resumes after the watch stops cannot start a read")
    func stoppedWatchIgnoresReadyTick() async throws {
        let rig = Rig()
        rig.driver.geometryChanged(Rig.geometry(physicalOrientation: nil))
        try #require(rig.driver.acceptsFoldReading)
        let source = try #require(rig.source as? PollingFoldStateSource)
        let watch = source.start(following: rig.driver) {
            // The timer has fired, but the watch is cancelled before it handles the tick.
            await rig.driver.stop()
        }
        await watch.value
        #expect(!source.isFollowing)
        await rig.driver.stop()
        #expect(await rig.service.foldReads() == 0)
    }

    @Test("A read that ends during an operation lets the watch read again once the operation is over")
    func readEndingDuringOperation() async throws {
        let rig = Rig(poll: .milliseconds(10))
        await rig.service.setReading(MirrorDeviceFold(pose: .book, panel: .inner, hingeAngleDegrees: 130))
        await rig.service.holdNextRead()
        rig.start()
        #expect(await eventually { await rig.service.isHoldingRead() })
        rig.host.isOperationInFlight = true
        await rig.service.releaseRead()
        #expect(await eventually { !rig.driver.isReadingFold })
        rig.host.isOperationInFlight = false
        let before = await rig.service.foldReads()
        #expect(await eventually { await rig.service.foldReads() > before })
        await rig.driver.stop()
    }

    @Test("A retry that finds the mirror hidden lets the watch read again once it is shown")
    func retryWhileHidden() async throws {
        let rig = Rig(poll: .milliseconds(10))
        await rig.service.failNextRead()
        rig.start()
        #expect(await eventually { await rig.service.foldReads() == 1 })
        rig.driver.isActive = false
        // The retry comes one second after the failure and finds the mirror hidden.
        #expect(await eventually { !rig.driver.isReadingFold })
        rig.driver.isActive = true
        #expect(await eventually { await rig.service.foldReads() > 1 })
        await rig.driver.stop()
    }

    @Test("A pushed reading is shown without a read of the client's own, under the same gates")
    func observedReadings() async throws {
        let rig = Rig(observed: true)
        await rig.service.setReading(MirrorDeviceFold(pose: .book, panel: .inner, hingeAngleDegrees: 130))
        rig.start()
        #expect(await eventually { rig.driver.fold?.pose == .book })
        let reads = await rig.service.foldReads()

        // A change made elsewhere arrives as a push.
        rig.service.push(.available(MirrorDeviceFold(pose: .laptop, panel: .inner, hingeAngleDegrees: 110)))
        #expect(await eventually { rig.driver.fold?.pose == .laptop })
        #expect(await rig.service.foldReads() == reads)

        // An operation in flight publishes its own result: the push is not shown.
        rig.host.isOperationInFlight = true
        rig.service.push(.available(MirrorDeviceFold(pose: .closed, panel: .cover, hingeAngleDegrees: 0)))
        try await Task.sleep(for: .milliseconds(40))
        #expect(rig.driver.fold?.pose == .laptop)
        rig.host.isOperationInFlight = false

        // A lost connection keeps the fold shown; a device that cannot be read clears it.
        rig.service.push(.stale(TrailClientError(code: .daemonUnavailable, message: "Reconnecting.")))
        try await Task.sleep(for: .milliseconds(40))
        #expect(rig.driver.fold?.pose == .laptop)
        rig.service.push(.unavailable(TrailClientError(code: .capabilityUnavailable, message: "Off.")))
        #expect(await eventually { rig.driver.fold == nil })
        #expect(await rig.service.foldReads() == reads)
        await rig.driver.stop()
    }

    @Test("A client that only watches still follows the fold, and cannot change it")
    func watchingFollowsTheFold() async throws {
        let rig = Rig(poll: .milliseconds(10))
        rig.host.acceptsFoldInput = false
        rig.host.watchesOnly = true
        await rig.service.setReading(MirrorDeviceFold(pose: .book, panel: .inner, hingeAngleDegrees: 130))
        rig.start()
        #expect(await eventually { rig.driver.fold?.pose == .book })
        await rig.service.setReading(MirrorDeviceFold(pose: .laptop, panel: .inner, hingeAngleDegrees: 110))
        #expect(await eventually { rig.driver.fold?.pose == .laptop })
        rig.driver.setPose(.closed)
        #expect(rig.host.operations == 0)
        await rig.driver.stop()
    }

    @Test("A geometry re-read holds the mirror's frames back until it lands, then reads the fold")
    func geometryRefresh() async throws {
        let rig = Rig()
        await rig.service.setReading(MirrorDeviceFold(pose: .book, panel: .inner, hingeAngleDegrees: 130))
        await rig.service.setGeometry(Rig.geometry(physicalOrientation: "landscapeLeft"))
        rig.start()
        #expect(await eventually { rig.driver.fold?.pose == .book })
        let readsBefore = await rig.service.foldReads()
        let applied = GeometryBox()
        rig.driver.refreshGeometry { applied.value = $0 }
        #expect(rig.driver.isRefreshingGeometry)
        #expect(rig.driver.mirror.awaitsGeometry)
        #expect(!rig.driver.acceptsFoldReading)
        #expect(await eventually { !rig.driver.isRefreshingGeometry })
        #expect(applied.value?.physicalOrientation == "landscapeLeft")
        #expect(!rig.driver.mirror.awaitsGeometry)
        #expect(await eventually { await rig.service.foldReads() > readsBefore })
        await rig.driver.stop()
    }

    @Test("A single-panel device never reads or changes a pose")
    func singlePanel() async throws {
        let rig = Rig(foldable: false)
        rig.start()
        rig.driver.setPose(.book)
        rig.driver.driveHinge(to: 90)
        try await Task.sleep(for: .milliseconds(30))
        #expect(rig.driver.fold == nil)
        #expect(rig.host.operations == 0)
        #expect(rig.commands.values.isEmpty)
        #expect(await rig.service.foldReads() == 0)
        await rig.driver.stop()
    }

    @Test("After a drive, a reading is followed only past the sensor lag and when far off")
    func drivenFoldRule() {
        let stale = MirrorDeviceFold(pose: .closed, panel: .cover, hingeAngleDegrees: 0)
        let snapped = MirrorDeviceFold(pose: .open, panel: .inner, hingeAngleDegrees: 180)
        // The previous angle still read within the lag: the driven angle stays.
        #expect(FoldDeviceDriver.drivenFold(reading: stale, driven: 140, sinceDrive: .seconds(1))?
            .hingeAngleDegrees == 140)
        // The guest snaps 177° to the open pose: near enough, the driven angle and no pose.
        let kept = FoldDeviceDriver.drivenFold(reading: snapped, driven: 177, sinceDrive: .seconds(5))
        #expect(kept?.hingeAngleDegrees == 177)
        #expect(kept?.pose == nil)
        #expect(kept?.panel == .inner)
        // Far off past the lag: someone else turned the hinge.
        #expect(FoldDeviceDriver.drivenFold(reading: stale, driven: 140, sinceDrive: .seconds(5)) == nil)
    }
}

// MARK: - Rig

@MainActor
private final class Rig {
    let service: FakeFoldService
    let host: FakeFoldHost
    let commands: CommandLog
    let driver: FoldDeviceDriver
    let source: any FoldStateSource
    private let foldable: Bool

    /// The watch polls every `poll`: rarely unless a test follows it, so reads stay countable.
    /// `ticked` replaces the timer with ticks the test fires (`ticks`).
    init(
        foldable: Bool = true,
        uptime: Double = 0,
        poll: Duration = .seconds(60),
        observed: Bool = false,
        ticked: Bool = false
    ) {
        self.foldable = foldable
        let service = FakeFoldService()
        let host = FakeFoldHost()
        let commands = CommandLog()
        self.service = service
        self.host = host
        self.commands = commands
        source = if observed {
            ObservedFoldStateSource()
        } else if ticked {
            TickedFoldStateSource()
        } else {
            PollingFoldStateSource(interval: poll)
        }
        let mirror = FoldMirrorController(
            stream: MirrorStreamSession(deviceID: "ios:duo", host: NoStreamHost()),
            modelSource: { _, _, _ in nil }
        )
        driver = FoldDeviceDriver(
            deviceID: "ios:duo",
            service: service,
            mirror: mirror,
            // The device turns as told; the hinge sensor keeps its own reading (`drivenFold`).
            sender: { command in
                await commands.append(command)
                if case let .orientation(orientation) = command { try await service.turn(to: orientation.rawValue) }
            },
            stateSource: source,
            timing: FoldDeviceDriver.Timing(
                driveReadingLag: .seconds(3),
                coastStep: .milliseconds(4)
            ),
            uptime: { uptime }
        )
        driver.host = host
    }

    var ticks: FoldWatchTicks? { (source as? TickedFoldStateSource)?.ticks }

    func start() {
        var geometry = Self.geometry(physicalOrientation: nil)
        geometry.isFoldable = foldable
        geometry.foldPanel = foldable ? .inner : nil
        driver.geometryChanged(geometry)
        driver.start()
    }

    static func geometry(physicalOrientation: String?) -> MirrorScreenGeometry {
        MirrorScreenGeometry(
            viewportX: 0,
            viewportY: 0,
            viewportWidth: 951,
            viewportHeight: 669,
            pixelWidth: 2_853,
            pixelHeight: 2_007,
            scale: 3,
            orientation: "portrait",
            physicalOrientation: physicalOrientation,
            isFoldable: true,
            foldPanel: .inner
        )
    }
}

/// The polling watch, on ticks the test fires instead of a timer.
@MainActor
private final class TickedFoldStateSource: FoldStateSource {
    let ticks = FoldWatchTicks()
    private let polling = PollingFoldStateSource()

    func start(following driver: FoldDeviceDriver) {
        polling.start(following: driver) { [ticks] in try await ticks.next() }
    }

    func stop() { polling.stop() }
}

/// The watch's timer, fired by the test. `fire()` returns once the watch has handled the tick
/// and waits for the next one: a read the tick started is then in flight or already over.
@MainActor
private final class FoldWatchTicks {
    private var pending: CheckedContinuation<Void, any Error>?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// The watch waits here for its next tick; cancelling the watch ends the wait.
    func next() async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                resumeWaiters()
            }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
    }

    func fire() async {
        await untilWatchWaits()
        let tick = pending
        pending = nil
        tick?.resume()
        await untilWatchWaits()
    }

    private func untilWatchWaits() async {
        guard pending == nil else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// The watch ended: its wait ends, and so does a `fire()` waiting for a watch that is gone.
    private func cancel() {
        let tick = pending
        pending = nil
        tick?.resume(throwing: CancellationError())
        resumeWaiters()
    }

    private func resumeWaiters() {
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }
}

@MainActor
private final class GeometryBox {
    var value: MirrorScreenGeometry?
}

@MainActor
private final class CommandLog {
    private(set) var values: [ScreenStreamCommand] = []

    func append(_ command: ScreenStreamCommand) {
        values.append(command)
    }
}

@MainActor
private final class FakeFoldHost: FoldDeviceHost {
    var acceptsFoldInput = true
    /// A client that only watches reads the fold without taking input; nil follows input.
    var watchesOnly: Bool?
    var canReadFold: Bool { watchesOnly ?? acceptsFoldInput }
    var canRotate = true
    var isOperationInFlight = false
    private(set) var operations = 0
    private(set) var failures: [String] = []
    private(set) var refusedTurns: [DevicePhysicalOrientation] = []
    private(set) var operationTask: Task<Void, Never>?

    func turnRefused(to orientation: DevicePhysicalOrientation, error: any Error) {
        refusedTurns.append(orientation)
        failures.append((error as? TrailClientError)?.code.rawValue ?? String(describing: error))
    }

    func runFoldOperation(
        _ operation: @escaping @Sendable () async throws -> MirrorDeviceFold,
        undo: @escaping @MainActor () -> Void,
        completion: @escaping @MainActor (MirrorDeviceFold) -> Void
    ) -> Bool {
        guard acceptsFoldInput, operationTask == nil else { return false }
        operations += 1
        isOperationInFlight = true
        operationTask = Task { [weak self] in
            defer {
                self?.isOperationInFlight = false
                self?.operationTask = nil
            }
            do {
                completion(try await operation())
            } catch {
                undo()
                self?.failures.append((error as? TrailClientError)?.code.rawValue ?? String(describing: error))
            }
        }
        return true
    }
}

private actor FakeFoldService: FoldDeviceServicing {
    private var reading = MirrorDeviceFold(pose: nil)
    private var poseResult: MirrorDeviceFold?
    private var geometry: MirrorScreenGeometry?
    private var reads = 0
    private var poses: [FoldPoseName] = []
    /// The next change times out (the runtime already waited past a late panel).
    private var failsNextPose = false
    private var refusesNextTurn = false
    private var holdsNextRead = false
    private var heldRead: CheckedContinuation<Void, Never>?
    private var failsNextRead = false

    func setReading(_ fold: MirrorDeviceFold) { reading = fold }
    func setPoseResult(_ fold: MirrorDeviceFold) { poseResult = fold }
    func setGeometry(_ geometry: MirrorScreenGeometry) { self.geometry = geometry }
    func turn(to orientation: String) throws {
        if refusesNextTurn {
            refusesNextTurn = false
            throw TrailClientError(code: .timeout, message: "The device did not turn.", retryable: true)
        }
        reading.physicalOrientation = orientation
    }

    func refuseNextTurn() { refusesNextTurn = true }
    func failNextPose() { failsNextPose = true }

    /// What the daemon would push on the `fold` topic.
    private nonisolated let pushed = AsyncThrowingStream<MirrorFoldObservation, any Error>.makeStream()

    nonisolated func push(_ observation: MirrorFoldObservation) { pushed.continuation.yield(observation) }

    nonisolated func observeDeviceFold(deviceID _: String) -> AsyncThrowingStream<MirrorFoldObservation, any Error> {
        pushed.stream
    }

    func foldReads() -> Int { reads }
    func requestedPoses() -> [FoldPoseName] { poses }

    /// The next read waits until `releaseRead()`.
    func holdNextRead() { holdsNextRead = true }
    func isHoldingRead() -> Bool { heldRead != nil }
    func releaseRead() {
        heldRead?.resume()
        heldRead = nil
    }

    func failNextRead() { failsNextRead = true }

    func deviceFold(deviceID _: String) async throws -> MirrorDeviceFold {
        reads += 1
        if failsNextRead {
            failsNextRead = false
            throw TrailClientError(code: .timeout, message: "The fold could not be read.", retryable: true)
        }
        if holdsNextRead {
            holdsNextRead = false
            await withCheckedContinuation { heldRead = $0 }
        }
        return reading
    }

    func changeDevicePose(deviceID _: String, pose: FoldPoseName) async throws -> MirrorDeviceFold {
        poses.append(pose)
        if failsNextPose {
            failsNextPose = false
            throw TrailClientError(code: .timeout, message: "The foldable did not light the panel in time.", retryable: true)
        }
        let result = poseResult ?? MirrorDeviceFold(
            pose: pose,
            panel: pose.presetPanel,
            // As the daemon: the tent and the laptop turn to their own orientation, others keep it.
            physicalOrientation: pose.ownOrientation ?? reading.physicalOrientation
        )
        reading = result
        return result
    }

    func screenInfo(deviceID _: String) async throws -> MirrorScreenGeometry {
        guard let geometry else { throw TrailClientError(code: .timeout, message: "No geometry.", retryable: true) }
        return geometry
    }
}

private struct NoStreamHost: MirrorStreamHosting {
    func openScreenStream(deviceID _: String) async throws -> ScreenStream {
        throw TrailClientError(code: .timeout, message: "No stream in the driver tests.", retryable: false)
    }

    func ensureDaemon() async throws {}

    func performFinite(_: ScreenStreamCommand, deviceID _: String, after error: any Error) async throws {
        throw error
    }
}

@MainActor
private func eventually(
    timeout: Duration = .seconds(3),
    _ condition: @MainActor () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        do {
            try await Task.sleep(for: .milliseconds(5))
        } catch {
            return await condition()
        }
    }
    return await condition()
}

@MainActor
private final class LoadCounter {
    var count = 0
}

private struct NotStartedError: Error {}
