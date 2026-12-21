import Dispatch
import Foundation
import TrailIOSDeviceFrame
import TrailRuntime

/// The `dtuhidd` input transport: every button, key and touch goes through the guest digitizer
/// service (`IOSSimulatorDTUHIDConnection`).
///
/// Xcode 27's CoreSimulator drops legacy Indigo buttons and keys on every boot, and this is the
/// path Device Hub itself uses, so it survives Device Hub attaching. A touch names its panel by an
/// explicit target: the main-screen alias on a single-panel device, the lit panel's listed
/// touchscreen on a multi-panel one (`IOSSimulatorTouchscreenDirectory`). Keys belong to the whole
/// device and type into whichever panel's app has focus. When `dtuhidd` cannot take an event the
/// action fails typed — this transport never falls back to another one; that choice is made once,
/// up front, by `IOSSimulatorInputTransportSelector`.
actor IOSSimulatorDTUHIDTransport: IOSSimulatorInputTransport {
    private enum TouchPhase {
        case down
        case move
        case up

        func dtuPhase(began: Bool) -> IOSSimulatorDTUHIDWire.ContactPhase {
            switch self {
            case .down: began ? .start : .position
            case .move: .position
            case .up: .end
            }
        }
    }

    private struct ActiveInteractivePointer: Sendable {
        let gestureID: String
        /// Touchscreen (and panel) the gesture began on; every later phase stays on it.
        let target: UInt64
        let display: ScreenDisplay?
        var sequence: UInt64
        /// Which wire each frame takes and which fingers are still down (see the tracker).
        var tracker: IOSSimulatorInteractiveTouchTracker
    }

    /// Two Home presses this far apart open the App Switcher (measured on iPhone 18 Pro, 27.2;
    /// Baguette uses the same gap). A single press needs no hold between down and up.
    static let appSwitcherPressGapMilliseconds: UInt64 = 150
    static let keyHoldMilliseconds: UInt64 = 40

    /// How long a tap keeps the finger down. 50 ms registered every time it was tried (measured
    /// iPhone 17 Pro, iOS 27.2: 40/40 on a SwiftUI button, 24/24 on React Native tabs
    /// in a production app, 10/10 on a UIKit list row in Settings; the SwiftUI button also took 40/40 at 25 and
    /// 12 ms). It was 110 ms, a fixed choice with no measurement behind it.
    /// `TRAIL_IOS_TAP_HOLD_MS` overrides it in the daemon's environment, to measure another hold
    /// (performance probes). Never set in product use.
    static let tapHoldMilliseconds: UInt64 = ProcessInfo.processInfo.environment["TRAIL_IOS_TAP_HOLD_MS"]
        .flatMap(UInt64.init).map { min(max($0, 1), 1_000) } ?? 50

    private let udid: String
    private let dtuTiming: IOSSimulatorDTUHIDConnection.Timing
    private var frameworks: IOSSimulatorPrivateFrameworks?
    private var dtu: IOSSimulatorDTUHIDConnection?
    private var touchscreens: IOSSimulatorTouchscreenDirectory?
    /// Universal HID service connection that carries multi-contact reports; opened on the first
    /// multi-finger gesture and closed with the transport.
    private var universalHID: IOSSimulatorXPCChannel?
    private var activeInteractivePointer: ActiveInteractivePointer?
    /// Each finger's 0x09 contact identifier (a lifted finger's identifier reused at once left that
    /// finger down in the guest).
    private var contactIdentifiers = DigitizerContactIdentifiers()
    /// When each finger still down landed, for `minimumContactDuration`.
    private var contactLandedAt: [UInt8: ContinuousClock.Instant] = [:]
    /// The guest dropped the lift of a contact that lasted only a report or two (8 and 24 ms in the
    /// a user-visible lift): the finger stayed down in the app. A lift that comes sooner waits.
    private static let minimumContactDuration: Duration = .milliseconds(50)
    /// When the finger on the digitizer path landed, for the hand-over to 0x09.
    private var digitizerLandedAt: ContinuousClock.Instant?
    /// Screen edges the current contact began on, carried by each of its events.
    private var contactEdge: IOSSimulatorDTUHIDWire.Edge = []

    init(udid: String, dtuTiming: IOSSimulatorDTUHIDConnection.Timing = .init()) {
        self.udid = udid
        self.dtuTiming = dtuTiming
    }

    /// Pays the `dtuhidd` demand launch and per-peer service creation before the first input; a
    /// multi-panel device also lists its touchscreens so its first touch names a panel at once.
    func prepare(multiPanel: Bool) async throws {
        try await readyDTU()
        if multiPanel {
            try await readyTouchscreens().prepare()
        }
    }

    func perform(
        _ action: PhysicalInputAction,
        geometry: ScreenGeometry,
        onDispatchStart: @escaping @Sendable () async -> Void
    ) async throws -> PlatformActionResult {
        let resolutionStarted = DispatchTime.now().uptimeNanoseconds
        let textPlan: [IOSSimulatorInputPlan.Keystroke]?
        if case let .typeFocused(text) = action {
            textPlan = try IOSSimulatorInputPlan.keyboardPlan(for: text)
        } else {
            textPlan = nil
        }
        let points = try IOSSimulatorInputPlan.resolvedPoints(for: action, geometry: geometry)
        let multiTouch: (gesture: MultiTouchGesture, plan: MultiTouchPlan)?
        if case let .multiTouch(gesture) = action {
            let viewport = geometry.viewportInScreenPoints
            multiTouch = (gesture, try gesture.plan(screenAspectRatio: viewport.width / viewport.height))
        } else {
            multiTouch = nil
        }
        let resolutionFinished = DispatchTime.now().uptimeNanoseconds

        try await readyDTU()
        let target = try await touchTarget(for: action, display: geometry.display)
        let dispatchStarted = DispatchTime.now().uptimeNanoseconds
        await onDispatchStart()
        switch action {
        case .tap:
            try await tap(points.start, holdMilliseconds: Self.tapHoldMilliseconds, target: target)
        case .doubleTap:
            try await tap(points.start, holdMilliseconds: 80, target: target)
            try await IOSSimulatorInputPlan.sleep(milliseconds: 100, outcomeKnown: false)
            do {
                try await tap(points.start, holdMilliseconds: 80, target: target)
            } catch {
                throw IOSSimulatorInputPlan.unknownOutcome(error)
            }
        case let .longPress(_, duration):
            try await tap(points.start, holdMilliseconds: duration.milliseconds, target: target)
        case let .swipe(_, _, duration):
            try await gesture(
                from: points.start,
                to: points.end,
                initialHoldMilliseconds: 0,
                movementMilliseconds: duration.milliseconds,
                target: target
            )
        case let .drag(_, _, holdDuration, moveDuration):
            try await gesture(
                from: points.start,
                to: points.end,
                initialHoldMilliseconds: holdDuration.milliseconds,
                movementMilliseconds: moveDuration.milliseconds,
                target: target
            )
        case .typeFocused:
            try await type(textPlan ?? [])
        case let .pressKey(key, modifiers):
            try await press(IOSSimulatorInputPlan.keystroke(for: key, modifiers: modifiers))
        case .home:
            try await pressHome()
        case .back:
            throw TrailError(
                code: .inputUnsupported,
                message: "System Back is unavailable on iOS Simulator."
            )
        case .appSwitcher:
            try await pressHome()
            do {
                try await IOSSimulatorInputPlan.sleep(milliseconds: Self.appSwitcherPressGapMilliseconds, outcomeKnown: false)
                try await pressHome()
            } catch {
                throw IOSSimulatorInputPlan.unknownOutcome(error)
            }
        case .shake:
            throw TrailError(
                code: .inputUnsupported,
                message: "iOS Simulator Shake is dispatched by the Session host bridge."
            )
        case .pressButton:
            throw TrailError(
                code: .inputUnsupported,
                message: "iOS Simulator hardware buttons are dispatched by the Session with the chrome's usage."
            )
        case .multiTouch:
            // Played below: the plan is already resolved, and its touches are the result.
            break
        }
        if let multiTouch {
            try await playMultiTouch(multiTouch.plan, geometry: geometry, target: target)
        }
        let dispatchFinished = DispatchTime.now().uptimeNanoseconds
        return PlatformActionResult(
            resolution: IOSSimulatorInputPlan.resolution(for: action, geometry: geometry),
            resolutionNanoseconds: resolutionFinished - resolutionStarted,
            dispatchNanoseconds: dispatchFinished - dispatchStarted,
            touches: multiTouch.map { $0.gesture.performedTouches($0.plan) } ?? PerformedTouch(action).map { [$0] } ?? []
        )
    }

    /// The Session resolves the gesture's display before touch-down;
    /// its `contentRotation` maps every phase's upright point to the native digitizer (a turned
    /// single panel too) and a multi-panel device's touches go to its touchscreen. The gesture
    /// stays on that display until it ends.
    func performInteractivePointer(
        _ event: InteractivePointerEvent,
        panel: ScreenDisplay?,
        voiceOverReadsTouch: Bool
    ) async throws {
        guard var active = activeInteractivePointer else {
            guard event.phase == .began else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The interactive pointer phase is stale or out of order."
                )
            }
            guard event.sequence == 1 else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "An interactive pointer must begin at sequence one."
                )
            }
            try await readyDTU()
            let target = try await touchTarget(for: panel)
            var started = ActiveInteractivePointer(
                gestureID: event.gestureID,
                target: target,
                display: panel,
                sequence: event.sequence,
                tracker: IOSSimulatorInteractiveTouchTracker(singleFingerOnDigitizer: voiceOverReadsTouch, startsOnEdge: { point in
                    !IOSSimulatorDTUHIDWire.Edge(
                        startingAt: IOSSimulatorInputPlan.digitizerPoint(point, display: panel)
                    ).isEmpty
                })
            )
            do {
                try await play(&started, event)
            } catch {
                // The first frame may have reached the guest before it failed, and the daemon keeps
                // no gesture after a failed start (no frame of it follows): lift what may be down
                // now, or every next gesture is refused as a conflict.
                await releaseFailedStart(started)
                throw IOSSimulatorInputPlan.unknownOutcome(error)
            }
            activeInteractivePointer = event.isFinal ? nil : started
            return
        }
        guard active.gestureID == event.gestureID else {
            throw TrailError(
                code: .claimConflict,
                message: "An interactive pointer gesture is already active."
            )
        }
        guard active.sequence < UInt64.max, event.sequence == active.sequence + 1 else {
            throw TrailError(
                code: .invalidArgument,
                message: "The interactive pointer phase is stale or out of order."
            )
        }
        do {
            try await play(&active, event)
        } catch {
            // A failed final frame still ends the gesture: keeping it would refuse every next touch.
            if event.isFinal { activeInteractivePointer = nil }
            throw IOSSimulatorInputPlan.unknownOutcome(error)
        }
        active.sequence = event.sequence
        activeInteractivePointer = event.isFinal ? nil : active
    }

    /// Best-effort lift of the fingers a gesture's failed first frame may have put down.
    private func releaseFailedStart(_ started: ActiveInteractivePointer) async {
        do {
            for step in started.tracker.release() {
                try await write(step, display: started.display, target: started.target)
            }
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Best-effort release after a failed pointer start failed for \(self.udid, privacy: .id); cause=\(error: error)"
            )
        }
        contactIdentifiers.releaseAll(at: .now)
        contactLandedAt.removeAll()
    }

    /// Writes one frame's steps (`IOSSimulatorInteractiveTouchTracker.advance`) to the guest.
    private func play(
        _ active: inout ActiveInteractivePointer,
        _ event: InteractivePointerEvent
    ) async throws {
        let steps = active.tracker.advance(event)
        for (index, step) in steps.enumerated() {
            let handsOver = index < steps.count - 1
            if handsOver, case .single(_, .up) = step, let landed = digitizerLandedAt {
                // The digitizer finger lifts and lands again on 0x09 at the same point: sent back to
                // back (or after a landing just as short), the guest kept the digitizer touch down for
                // good. The lift waits out a contact's minimum, and the 0x09
                // landing waits as long again.
                try await Task.sleep(until: landed + Self.minimumContactDuration, clock: .continuous)
                try await write(step, display: active.display, target: active.target)
                try await Task.sleep(for: Self.minimumContactDuration)
                continue
            }
            try await write(step, display: active.display, target: active.target)
        }
    }

    private func write(
        _ step: IOSSimulatorInteractiveTouchTracker.Step,
        display: ScreenDisplay?,
        target: UInt64
    ) async throws {
        switch step {
        case let .single(point, stage):
            let phase: TouchPhase = switch stage {
            case .down: .down
            case .move: .move
            case .up: .up
            }
            try await touch(
                IOSSimulatorInputPlan.digitizerPoint(point, display: display),
                phase: phase,
                began: stage == .down,
                target: target
            )
            if stage == .down { digitizerLandedAt = .now } else if stage == .up { digitizerLandedAt = nil }
        case let .contacts(contacts):
            try await sendContacts(
                contacts.map { ($0.id, $0.point, $0.touching) },
                display: display,
                target: target
            )
        }
    }

    func close() async {
        if let active = activeInteractivePointer {
            do {
                for step in active.tracker.release() {
                    try await write(step, display: active.display, target: active.target)
                }
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Best-effort active pointer release failed for \(self.udid, privacy: .id); cause=\(error: error)"
                )
            }
            activeInteractivePointer = nil
        }
        contactIdentifiers.releaseAll(at: .now)
        contactLandedAt.removeAll()
        if let dtu {
            // `dtuhidd` resets its services the instant the peer leaves; let the last events land.
            await dtu.sendBarrier()
            try? await Task.sleep(nanoseconds: 80_000_000)
            dtu.close()
            self.dtu = nil
        }
        touchscreens?.close()
        touchscreens = nil
        universalHID?.cancel()
        universalHID = nil
    }

    /// A connection whose peer went away re-proves liveness (its services were reset) before the
    /// next event; a healthy one costs one lock read.
    @discardableResult
    private func readyDTU() async throws -> IOSSimulatorDTUHIDConnection {
        var reconnected = false
        while true {
            let reused = dtu != nil
            let connection: IOSSimulatorDTUHIDConnection
            if let dtu {
                connection = dtu
            } else {
                connection = IOSSimulatorDTUHIDConnection(
                    channel: try IOSSimulatorXPCChannel.connect(
                        device: try resolveBootedDevice(),
                        service: IOSSimulatorDTUHIDWire.digitizerService,
                        label: "app.vivaz.trail.ios-simulator.dtuhid.\(udid)"
                    ),
                    timing: dtuTiming
                )
                dtu = connection
            }
            do {
                try await connection.activateIfNeeded()
                return connection
            } catch {
                if dtu === connection {
                    connection.close()
                    dtu = nil
                }
                guard Self.shouldReconnect(reusedConnection: reused, alreadyReconnected: reconnected, error: error) else {
                    throw error
                }
                reconnected = true
                IOSSimulatorLog.runtime.debug(
                    "dtuhid connection for \(self.udid, privacy: .id) was stale; reconnecting once; cause=\(error: error)"
                )
            }
        }
    }

    /// A reused connection that failed its reactivation (the peer went away, its XPC connection was
    /// invalidated) is rebuilt once inside the same call. A connection that was just created and
    /// failed already spent the full liveness retry budget, and cancellation is never retried.
    static func shouldReconnect(reusedConnection: Bool, alreadyReconnected: Bool, error: any Error) -> Bool {
        guard reusedConnection, !alreadyReconnected, !(error is CancellationError) else { return false }
        return (error as? TrailError)?.code == .deviceNotReady
    }

    private func readyTouchscreens() throws -> IOSSimulatorTouchscreenDirectory {
        if let touchscreens { return touchscreens }
        let directory = IOSSimulatorTouchscreenDirectory(
            channel: try IOSSimulatorXPCChannel.connect(
                device: try resolveBootedDevice(),
                service: IOSSimulatorTouchscreenWire.service,
                label: "app.vivaz.trail.ios-simulator.touchscreens.\(udid)"
            ),
            timeoutNanoseconds: dtuTiming.livenessTimeoutNanoseconds
        )
        touchscreens = directory
        return directory
    }

    /// Where a finite action's contact lands; buttons and keys carry no contact.
    private func touchTarget(
        for action: PhysicalInputAction,
        display: ScreenDisplay?
    ) async throws -> UInt64 {
        switch action {
        case .tap, .doubleTap, .longPress, .swipe, .drag, .multiTouch:
            try await touchTarget(for: display)
        case .typeFocused, .pressKey, .home, .appSwitcher, .back, .shake, .pressButton:
            IOSSimulatorTouchscreenWire.mainScreenAlias
        }
    }

    private func touchTarget(for display: ScreenDisplay?) async throws -> UInt64 {
        guard let display, display.isFoldable else {
            return IOSSimulatorTouchscreenWire.mainScreenAlias
        }
        return try await readyTouchscreens().target(screenID: display.identifier)
    }

    private func tap(_ point: CGPoint, holdMilliseconds: UInt64, target: UInt64) async throws {
        try await touch(point, phase: .down, began: true, target: target)
        do {
            try await IOSSimulatorInputPlan.sleep(milliseconds: holdMilliseconds, outcomeKnown: false)
            try await touch(point, phase: .up, began: false, target: target)
        } catch {
            throw IOSSimulatorInputPlan.unknownOutcome(error)
        }
    }

    private func gesture(
        from start: CGPoint,
        to end: CGPoint,
        initialHoldMilliseconds: UInt64,
        movementMilliseconds: UInt64,
        target: UInt64
    ) async throws {
        try await touch(start, phase: .down, began: true, target: target)
        do {
            if initialHoldMilliseconds > 0 {
                try await IOSSimulatorInputPlan.sleep(milliseconds: initialHoldMilliseconds, outcomeKnown: false)
            }
            let steps = max(1, Int((movementMilliseconds + 15) / 16))
            let stepMilliseconds = max(1, movementMilliseconds / UInt64(steps))
            for index in 1 ... steps {
                try await IOSSimulatorInputPlan.sleep(milliseconds: stepMilliseconds, outcomeKnown: false)
                let progress = Double(index) / Double(steps)
                let point = CGPoint(
                    x: start.x + (end.x - start.x) * progress,
                    y: start.y + (end.y - start.y) * progress
                )
                try await touch(point, phase: .move, began: false, target: target)
            }
            try await touch(end, phase: .up, began: false, target: target)
        } catch {
            throw IOSSimulatorInputPlan.unknownOutcome(error)
        }
    }

    private func type(_ plan: [IOSSimulatorInputPlan.Keystroke]) async throws {
        guard !plan.isEmpty else {
            throw TrailError(code: .invalidArgument, message: "Input text must not be empty.")
        }
        var dispatched = false
        do {
            for (position, stroke) in plan.enumerated() {
                if position > 0 {
                    try await IOSSimulatorInputPlan.sleep(
                        milliseconds: IOSSimulatorInputPlan.interKeyMilliseconds,
                        outcomeKnown: false
                    )
                }
                try await press(stroke)
                dispatched = true
            }
        } catch {
            if dispatched { throw IOSSimulatorInputPlan.unknownOutcome(error) }
            throw error
        }
    }

    private func press(_ stroke: IOSSimulatorInputPlan.Keystroke) async throws {
        let connection = try await readyDTU()
        var downModifiers: [IOSSimulatorInputPlan.Modifier] = []
        var keyDown = false
        do {
            for modifier in stroke.modifiers {
                try connection.send(IOSSimulatorDTUHIDWire.key(usage: UInt64(modifier.rawValue), state: .down))
                downModifiers.append(modifier)
            }
            try connection.send(IOSSimulatorDTUHIDWire.key(usage: UInt64(stroke.usage), state: .down))
            keyDown = true
            try await IOSSimulatorInputPlan.sleep(milliseconds: Self.keyHoldMilliseconds, outcomeKnown: false)
            try connection.send(IOSSimulatorDTUHIDWire.key(usage: UInt64(stroke.usage), state: .up))
            keyDown = false
            for modifier in stroke.modifiers.reversed() {
                try connection.send(IOSSimulatorDTUHIDWire.key(usage: UInt64(modifier.rawValue), state: .up))
                downModifiers.removeLast()
            }
            try await connection.confirmKeyRelease()
        } catch {
            // A chord that fails midway must not leave keys held down in the guest: release best-effort,
            // key first, then the modifiers that already went down in reverse order.
            if keyDown {
                do {
                    try connection.send(IOSSimulatorDTUHIDWire.key(usage: UInt64(stroke.usage), state: .up))
                } catch {
                    IOSSimulatorLog.runtime.debug(
                        "Best-effort key release after a failed chord failed; usage=\(stroke.usage, privacy: .public); cause=\(error: error)"
                    )
                }
            }
            for modifier in downModifiers.reversed() {
                do {
                    try connection.send(IOSSimulatorDTUHIDWire.key(usage: UInt64(modifier.rawValue), state: .up))
                } catch {
                    IOSSimulatorLog.runtime.debug(
                        "Best-effort modifier release after a failed chord failed; usage=\(modifier.rawValue, privacy: .public); cause=\(error: error)"
                    )
                }
            }
            if keyDown || !downModifiers.isEmpty { await connection.sendBarrier() }
            if keyDown || !downModifiers.isEmpty { throw IOSSimulatorInputPlan.unknownOutcome(error) }
            throw error
        }
    }

    func sendHardwareButton(_ usage: IOSHardwareButtonUsage, phase: HardwareButtonPhase) async throws {
        let connection = try await readyDTU()
        let button = IOSSimulatorDTUHIDWire.ConsumerButton(page: usage.page, code: usage.code)
        try connection.send(IOSSimulatorDTUHIDWire.button(button, state: phase == .down ? .down : .up))
        await connection.sendBarrier()
    }

    /// The Consumer "Menu" button is SpringBoard's Home on every iPhone, Face ID models included:
    /// no edge gesture, no frame lookup, one XPC send each way.
    private func pressHome() async throws {
        let connection = try await readyDTU()
        try connection.send(IOSSimulatorDTUHIDWire.button(.home, state: .down))
        do {
            try connection.send(IOSSimulatorDTUHIDWire.button(.home, state: .up))
            await connection.sendBarrier()
        } catch {
            throw IOSSimulatorInputPlan.unknownOutcome(error)
        }
    }

    private func readyUniversalHID() throws -> IOSSimulatorXPCChannel {
        if let universalHID { return universalHID }
        let channel = try IOSSimulatorXPCChannel.connect(
            device: try resolveBootedDevice(),
            service: IOSSimulatorTouchscreenWire.service,
            label: "app.vivaz.trail.ios-simulator.universalhid.\(udid)"
        )
        universalHID = channel
        return channel
    }

    /// Plays a multi-finger plan as 0x09 contact reports on the target panel's touchscreen
    /// (MT0). Points map through the same
    /// upright-to-digitizer conversion as a single touch, so a turned or folded panel behaves alike.
    private func playMultiTouch(
        _ plan: MultiTouchPlan,
        geometry: ScreenGeometry,
        target: UInt64
    ) async throws {
        try await readyDTU()
        var delivered = false
        do {
            try await plan.play(
                sleepMilliseconds: { try await IOSSimulatorInputPlan.sleep(milliseconds: $0, outcomeKnown: false) },
                send: { points, phase in
                    try await self.sendContacts(
                        points.enumerated().map { (UInt8($0.offset), $0.element, phase != .up) },
                        display: geometry.display,
                        target: target
                    )
                    delivered = true
                }
            )
        } catch {
            // A plan cut short may not have sent its lift: its fingers' identifiers rest as if they had
            // just lifted.
            contactIdentifiers.releaseAll(at: .now)
            contactLandedAt.removeAll()
            if delivered { throw IOSSimulatorInputPlan.unknownOutcome(error) }
            throw error
        }
    }

    /// One 0x09 contact report of every finger of a frame on the target panel's touchscreen,
    /// shared by the finite plan and the live pointer so both reach the device the same way. Each
    /// finger carries its own touch state and a contact identifier of its own (`contactIdentifiers`,
    /// from the frame's finger id).
    private func sendContacts(
        _ contacts: [(id: UInt8, point: NormalizedPoint, touching: Bool)],
        display: ScreenDisplay?,
        target: UInt64
    ) async throws {
        let channel = try readyUniversalHID()
        let lastLanding = contacts.filter { !$0.touching }.compactMap { contactLandedAt[$0.id] }.max()
        if let lastLanding, ContinuousClock.now - lastLanding < Self.minimumContactDuration {
            try await Task.sleep(until: lastLanding + Self.minimumContactDuration, clock: .continuous)
        }
        // After the wait, so a lifted identifier rests from the moment its lift is sent.
        let now = ContinuousClock.now
        let report = contacts.map {
            IOSSimulatorTouchscreenWire.ReportContact(
                id: contactIdentifiers.identifier(finger: $0.id, touching: $0.touching, at: now),
                point: IOSSimulatorInputPlan.digitizerPoint($0.point, display: display),
                touching: $0.touching
            )
        }
        var changed = false
        for contact in contacts {
            if contact.touching {
                if contactLandedAt[contact.id] == nil {
                    contactLandedAt[contact.id] = now
                    changed = true
                }
            } else {
                contactLandedAt[contact.id] = nil
                changed = true
            }
        }
        // Diagnostic on each landing and lift (never on a move): each contact's identifier and state
        // (a finger left down sticks in the guest).
        if changed {
            IOSSimulatorLog.runtime.debug(
                "0x09 contacts report down=\(report.count { $0.touching }, privacy: .public) up=\(report.count { !$0.touching }, privacy: .public) down.ids=\(report.filter(\.touching).map { Int($0.id) }, privacy: .public) up.ids=\(report.filter { !$0.touching }.map { Int($0.id) }, privacy: .public)"
            )
        }
        try channel.send(IOSSimulatorTouchscreenWire.contactsReport(
            contacts: report,
            serviceID: IOSSimulatorTouchscreenWire.touchscreenServiceID(target: target)
        ))
        await channel.sendBarrier()
    }

    private func touch(
        _ point: CGPoint,
        phase: TouchPhase,
        began: Bool,
        target: UInt64
    ) async throws {
        let connection = try await readyDTU()
        if began { contactEdge = IOSSimulatorDTUHIDWire.Edge(startingAt: point) }
        try connection.send(IOSSimulatorDTUHIDWire.touch(
            x: Double(point.x),
            y: Double(point.y),
            phase: phase.dtuPhase(began: began),
            edge: contactEdge,
            target: target
        ))
        await connection.sendBarrier()
    }

    private func resolveBootedDevice() throws -> NSObject {
        let frameworks: IOSSimulatorPrivateFrameworks
        if let loaded = self.frameworks {
            frameworks = loaded
        } else {
            do {
                frameworks = try IOSSimulatorPrivateFrameworks.loadActive(includingSimulatorKit: false)
            } catch {
                throw error.trailError(code: .inputUnsupported)
            }
            self.frameworks = frameworks
        }
        do {
            return try IOSSimulatorCoreSimulatorDevice.resolve(
                udid: udid,
                toolchain: frameworks.toolchain,
                requireBooted: true,
                unavailableCode: .inputUnsupported
            )
        } catch let error as TrailError where error.code == .deviceNotReady {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator is not booted for HID input.",
                retryable: true
            )
        }
    }
}
