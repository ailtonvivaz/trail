import CoreFoundation
import Darwin
import Dispatch
import Foundation
import ObjectiveC
import TrailIOSDeviceFrame
import TrailRuntime

enum IOSSystemNavigationStyle: Sendable, Equatable {
    case edgeGesture
    case homeButton

    static func resolve(
        cornerRadii: DeviceFrameCornerRadii?,
        geometry: ScreenGeometry
    ) -> Self {
        // A foldable's edge gesture goes through the built-in slot (the last registered panel)
        // in upright points; the Indigo Home button reaches SpringBoard on either panel.
        if geometry.display?.isFoldable == true {
            return .homeButton
        }
        let viewport = geometry.viewportInScreenPoints
        let shortEdge = min(viewport.width, viewport.height)
        let longEdge = max(viewport.width, viewport.height)
        if shortEdge > 0, longEdge / shortEdge >= 1.9 {
            return .edgeGesture
        }

        if let cornerRadii {
            let values = [
                cornerRadii.topLeft,
                cornerRadii.topRight,
                cornerRadii.bottomRight,
                cornerRadii.bottomLeft,
            ]
            return values.contains(where: { $0 > 0 }) ? .edgeGesture : .homeButton
        }
        return .homeButton
    }
}

/// The Indigo input transport: HID messages built by SimulatorKit and handed to
/// `SimDeviceLegacyHIDClient`.
///
/// This is the transport Trail used before `dtuhidd` (`47b032e5`), restored because Xcode 26 puts
/// no CoreDevice service in the guest at all — only `CoreSimulatorBridge`; the whole `dt*` family
/// is Xcode 27's. Both Xcode 26's and Xcode 27's SimulatorKit export the `IndigoHIDMessage*`
/// symbols and `SimDeviceLegacyHIDClient`, so one implementation serves both.
///
/// The IOHID parent/finger and SimulatorKit wrapper recipe is derived from Baguette 0.1.77
/// (Apache-2.0), pinned by this repository. Trail keeps no process-global symbol cache: raw
/// objects, function pointers, touch identifiers and completion callbacks are isolated here.
///
/// What it does not do is iPhone Duo: naming a panel needs the per-panel touchscreen service,
/// which is Xcode 27's, and a Duo cannot run on Xcode 26 in the first place. `prepare` says so
/// rather than quietly driving the wrong panel.
actor IOSSimulatorIndigoTransport: IOSSimulatorInputTransport {
    private typealias CreateDigitizerFn = @convention(c) (
        CFAllocator?, UInt64, UInt32, UInt32, UInt32, UInt32, UInt32,
        Double, Double, Double, Double, Double, Bool, Bool, UInt32
    ) -> Unmanaged<CFTypeRef>?
    private typealias CreateFingerFn = @convention(c) (
        CFAllocator?, UInt64, UInt32, UInt32, UInt32,
        Double, Double, Double, Double, Double, Bool, Bool, UInt32
    ) -> Unmanaged<CFTypeRef>?
    private typealias AppendEventFn = @convention(c) (CFTypeRef, CFTypeRef, UInt32) -> Void
    private typealias TrackpadWrapFn = @convention(c) (
        UnsafeRawPointer
    ) -> UnsafeMutableRawPointer?
    private typealias MouseEventFn = @convention(c) (
        UnsafePointer<CGPoint>, UnsafePointer<CGPoint>?, UInt32, Int32,
        CGFloat, CGFloat, UInt32
    ) -> UnsafeMutableRawPointer?
    private typealias ButtonFn = @convention(c) (
        UInt32, UInt32, UInt32
    ) -> UnsafeMutableRawPointer?
    private typealias HIDArbitraryFn = @convention(c) (
        UInt32, UInt32, UInt32, UInt32
    ) -> UnsafeMutableRawPointer?
    private typealias ServiceFn = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias HIDCompletion = @convention(block) @Sendable () -> Void

    private enum TouchPhase {
        case down
        case move
        case up

        var eventMask: UInt32 {
            switch self {
            case .down, .move: 0x07
            case .up: 0x06
            }
        }

        var isTouching: Bool { self != .up }
    }

    private struct ActiveInteractivePointer: Sendable {
        let gestureID: String
        let identifier: UInt32
        /// Panel the gesture began on; every later phase stays on it.
        let target: UInt32
        let display: ScreenDisplay?
        var sequence: UInt64
        var point: CGPoint
    }

    /// Indigo's built-in digitizer slot. On a multi-panel device the slot belongs to whichever
    /// integrated panel registered last (iPhone Duo: the inner panel), so touches there must
    /// name the lit panel's own registration, `0x40000000 | screenID` (Baguette's measurement).
    static let builtInDigitizerSlot: UInt32 = 0x32

    static func digitizerTarget(for geometry: ScreenGeometry) -> UInt32 {
        digitizerTarget(for: geometry.display)
    }

    static func digitizerTarget(for display: ScreenDisplay?) -> UInt32 {
        guard let display, display.isFoldable,
              let identifier = UInt32(exactly: display.identifier),
              identifier < 0x4000_0000
        else {
            return builtInDigitizerSlot
        }
        return 0x4000_0000 | identifier
    }

    private let udid: String
    private let completionQueue: DispatchQueue
    private var frameworks: IOSSimulatorPrivateFrameworks?
    private var client: AnyObject?
    /// The `SimDevice` the live `client` was built for; its `state` gates the next event.
    private var clientDevice: NSObject?
    private var isWarmed = false
    private var nextTouchIdentifier: UInt32 = 0
    private var activeInteractivePointer: ActiveInteractivePointer?

    private var createDigitizer: CreateDigitizerFn?
    private var createFinger: CreateFingerFn?
    private var appendEvent: AppendEventFn?
    private var wrapTrackpad: TrackpadWrapFn?
    private var makeMouseEvent: MouseEventFn?
    private var makeButton: ButtonFn?
    private var makeHID: HIDArbitraryFn?
    private var createPointerService: ServiceFn?
    private var createMouseService: ServiceFn?
    private var removePointerService: ServiceFn?

    init(udid: String) {
        self.udid = udid
        completionQueue = DispatchQueue(
            label: "app.vivaz.trail.ios-simulator.hid.\(udid)"
        )
    }

    /// Multi-finger input is not proven on the Indigo digitizer (Xcode 26 only; Xcode 27 uses the
    /// dtuhid transport), so it is refused instead of sent unverified.
    static var multiTouchUnsupported: TrailError {
        IOSSimulatorInputPlan.unsupported(
            "Multi-finger input on the iOS Simulator needs Xcode 27: the Indigo transport does not support it."
        )
    }

    func prepare(multiPanel: Bool) async throws {
        guard !multiPanel else {
            throw IOSSimulatorInputPlan.unsupported(
                "iPhone Duo input needs Xcode 27: the Indigo transport cannot name a panel."
            )
        }
        try await ensureReady()
    }

    func perform(
        _ action: PhysicalInputAction,
        geometry: ScreenGeometry,
        onDispatchStart: @escaping @Sendable () async -> Void
    ) async throws -> PlatformActionResult {
        let resolutionStarted = DispatchTime.now().uptimeNanoseconds
        if case .multiTouch = action {
            throw Self.multiTouchUnsupported
        }
        let textPlan: [IOSSimulatorInputPlan.Keystroke]?
        if case let .typeFocused(text) = action {
            textPlan = try IOSSimulatorInputPlan.keyboardPlan(for: text)
        } else {
            textPlan = nil
        }
        let points = try IOSSimulatorInputPlan.resolvedPoints(for: action, geometry: geometry)
        let target = Self.digitizerTarget(for: geometry)
        let resolutionFinished = DispatchTime.now().uptimeNanoseconds

        try await ensureReady()
        let dispatchStarted = DispatchTime.now().uptimeNanoseconds
        await onDispatchStart()
        switch action {
        case .tap:
            try await tap(points.start, holdMilliseconds: 110, target: target)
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
        case .multiTouch:
            throw Self.multiTouchUnsupported
        case .typeFocused:
            try await type(textPlan ?? [])
        case let .pressKey(key, modifiers):
            try await press(IOSSimulatorInputPlan.keystroke(for: key, modifiers: modifiers))
        case .home:
            try await openHome(style: .resolve(cornerRadii: nil, geometry: geometry))
        case .back:
            throw TrailError(
                code: .inputUnsupported,
                message: "System Back is unavailable on iOS Simulator."
            )
        case .appSwitcher:
            try await openAppSwitcher(style: .resolve(cornerRadii: nil, geometry: geometry))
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
        }
        let dispatchFinished = DispatchTime.now().uptimeNanoseconds
        return PlatformActionResult(
            resolution: IOSSimulatorInputPlan.resolution(for: action, geometry: geometry),
            resolutionNanoseconds: resolutionFinished - resolutionStarted,
            dispatchNanoseconds: dispatchFinished - dispatchStarted,
            touches: PerformedTouch(action).map { [$0] } ?? []
        )
    }

    /// The Session resolves the gesture's display before touch-down;
    /// its `contentRotation` maps every phase's upright point to the native digitizer (a turned
    /// single panel too) and a multi-panel device's touches name it. The gesture stays on that
    /// display until it ends.
    func performInteractivePointer(
        _ event: InteractivePointerEvent,
        panel: ScreenDisplay?,
        voiceOverReadsTouch _: Bool
    ) async throws {
        guard event.fingerCount == 1 else { throw Self.multiTouchUnsupported }
        switch event.phase {
        case .began:
            guard activeInteractivePointer == nil else {
                throw TrailError(
                    code: .claimConflict,
                    message: "An interactive pointer gesture is already active."
                )
            }
            guard event.sequence == 1 else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "An interactive pointer must begin at sequence one."
                )
            }
            try await ensureReady()
            let point = IOSSimulatorInputPlan.digitizerPoint(event.point, display: panel)
            let target = Self.digitizerTarget(for: panel)
            let identifier = newTouchIdentifier()
            try await touch(point, identifier: identifier, phase: .down, target: target)
            activeInteractivePointer = ActiveInteractivePointer(
                gestureID: event.gestureID,
                identifier: identifier,
                target: target,
                display: panel,
                sequence: event.sequence,
                point: point
            )
        case .moved, .ended, .cancelled:
            guard var active = activeInteractivePointer,
                  active.gestureID == event.gestureID,
                  active.sequence < UInt64.max,
                  event.sequence == active.sequence + 1
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The interactive pointer phase is stale or out of order."
                )
            }
            let point = IOSSimulatorInputPlan.digitizerPoint(event.point, display: active.display)
            let phase: TouchPhase = event.phase == .moved ? .move : .up
            do {
                try await touch(point, identifier: active.identifier, phase: phase, target: active.target)
            } catch {
                throw IOSSimulatorInputPlan.unknownOutcome(error)
            }
            if event.phase == .moved {
                active.sequence = event.sequence
                active.point = point
                activeInteractivePointer = active
            } else {
                activeInteractivePointer = nil
            }
        }
    }

    /// SimulatorKit's legacy button message carries Indigo button codes, not the HID usages the
    /// DeviceKit chrome declares, and no mapping between them is known: say so instead of guessing.
    func sendHardwareButton(_ usage: IOSHardwareButtonUsage, phase _: HardwareButtonPhase) async throws {
        throw TrailError(
            code: .inputUnsupported,
            message: "Hardware buttons need Xcode 27's CoreDevice HID path on iOS Simulator.",
            details: [
                .init(key: "usagePage", value: String(usage.page)),
                .init(key: "usage", value: String(usage.code)),
            ]
        )
    }

    func close() async {
        guard isWarmed, let client else { return }
        if let active = activeInteractivePointer {
            do {
                try await touch(
                    active.point,
                    identifier: active.identifier,
                    phase: .up,
                    target: active.target
                )
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Best-effort active pointer release failed for \(self.udid, privacy: .id); cause=\(error: error)"
                )
            }
            activeInteractivePointer = nil
        }
        if let removePointerService, let message = removePointerService() {
            do {
                try await send(message, to: client)
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Best-effort HID pointer service cleanup failed for \(self.udid, privacy: .id); cause=\(error: error)"
                )
            }
        }
        self.client = nil
        self.clientDevice = nil
        isWarmed = false
    }

    /// Whether a live HID client must be thrown away before the next event. `SimDeviceLegacyHIDClient`
    /// reports no invalidation and its send completion carries no error Trail can read, so a client
    /// that outlives its guest boot would swallow touches silently. The device state is the signal.
    /// An unreadable state keeps the client: rebuilding on every event would drop an interactive pointer
    /// between a drag's down and up, and a dead client still surfaces as a not-booted state later.
    static func clientNeedsRecreation(deviceState: UInt?) -> Bool {
        guard let deviceState else { return false }
        return deviceState != IOSSimulatorCoreSimulatorDevice.bootedState
    }

    private func ensureReady() async throws {
        if client != nil {
            let state = (clientDevice?.value(forKey: "state") as? NSNumber)?.uintValue
            guard let state else {
                IOSSimulatorLog.runtime.debug(
                    "Indigo HID client kept for \(self.udid, privacy: .id); device state unreadable"
                )
                return
            }
            guard Self.clientNeedsRecreation(deviceState: state) else { return }
            IOSSimulatorLog.runtime.debug(
                "Indigo HID client discarded for \(self.udid, privacy: .id); reason=device left Booted; state=\(state, privacy: .public)"
            )
            // The guest services died with the boot: no cleanup message can reach them.
            client = nil
            clientDevice = nil
            isWarmed = false
            activeInteractivePointer = nil
        }
        try resolveSymbols()
        let device = try resolveBootedDevice()
        let resolvedClient = try makeClient(device: device)
        clientDevice = device
        client = resolvedClient
        if let createPointerService, let message = createPointerService() {
            try await send(message, to: resolvedClient)
        }
        if let createMouseService, let message = createMouseService() {
            try await send(message, to: resolvedClient)
        }
        isWarmed = true
    }

    private func tap(_ point: CGPoint, holdMilliseconds: UInt64, target: UInt32) async throws {
        let identifier = newTouchIdentifier()
        try await touch(point, identifier: identifier, phase: .down, target: target)
        do {
            try await IOSSimulatorInputPlan.sleep(milliseconds: holdMilliseconds, outcomeKnown: false)
            try await touch(point, identifier: identifier, phase: .up, target: target)
        } catch {
            throw IOSSimulatorInputPlan.unknownOutcome(error)
        }
    }

    private func gesture(
        from start: CGPoint,
        to end: CGPoint,
        initialHoldMilliseconds: UInt64,
        movementMilliseconds: UInt64,
        target: UInt32,
        finalHoldMilliseconds: UInt64 = 0
    ) async throws {
        let identifier = newTouchIdentifier()
        try await touch(start, identifier: identifier, phase: .down, target: target)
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
                try await touch(point, identifier: identifier, phase: .move, target: target)
            }
            if finalHoldMilliseconds > 0 {
                try await IOSSimulatorInputPlan.sleep(milliseconds: finalHoldMilliseconds, outcomeKnown: false)
            }
            try await touch(end, identifier: identifier, phase: .up, target: target)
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
        guard let client, makeHID != nil else {
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit arbitrary HID is unavailable.")
        }
        var downModifiers: [IOSSimulatorInputPlan.Modifier] = []
        var keyDown = false
        do {
            for modifier in stroke.modifiers {
                try await sendHID(page: 0x07, usage: modifier.rawValue, operation: 1, on: client)
                downModifiers.append(modifier)
            }
            try await sendHID(page: 0x07, usage: stroke.usage, operation: 1, on: client)
            keyDown = true
            try await IOSSimulatorInputPlan.sleep(milliseconds: 40, outcomeKnown: false)
            try await sendHID(page: 0x07, usage: stroke.usage, operation: 2, on: client)
            keyDown = false
            for modifier in stroke.modifiers.reversed() {
                try await sendHID(page: 0x07, usage: modifier.rawValue, operation: 2, on: client)
                downModifiers.removeLast()
            }
        } catch {
            // A chord that fails midway must not leave keys held down in the guest: release best-effort,
            // key first, then the modifiers that already went down in reverse order.
            if keyDown {
                do {
                    try await sendHID(page: 0x07, usage: stroke.usage, operation: 2, on: client)
                } catch {
                    IOSSimulatorLog.runtime.debug(
                        "Best-effort key release after a failed chord failed; usage=\(stroke.usage, privacy: .public); cause=\(error: error)"
                    )
                }
            }
            for modifier in downModifiers.reversed() {
                do {
                    try await sendHID(page: 0x07, usage: modifier.rawValue, operation: 2, on: client)
                } catch {
                    IOSSimulatorLog.runtime.debug(
                        "Best-effort modifier release after a failed chord failed; usage=\(modifier.rawValue, privacy: .public); cause=\(error: error)"
                    )
                }
            }
            if keyDown || !downModifiers.isEmpty { throw IOSSimulatorInputPlan.unknownOutcome(error) }
            throw error
        }
    }

    private func sendHID(
        page: UInt32,
        usage: UInt32,
        operation: UInt32,
        on client: AnyObject
    ) async throws {
        guard let makeHID,
              let message = makeHID(0x32, page, usage, operation)
        else {
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit could not build a key event.")
        }
        try await send(message, to: client)
    }

    private func pressHome() async throws {
        guard let client, let makeButton else {
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit Home input is unavailable.")
        }
        guard let down = makeButton(0, 1, 0x33) else {
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit could not build the Home press.")
        }
        try await send(down, to: client)
        do {
            try await IOSSimulatorInputPlan.sleep(milliseconds: 100, outcomeKnown: false)
            guard let up = makeButton(0, 2, 0x33) else {
                throw IOSSimulatorInputPlan.unsupported("SimulatorKit could not build the Home release.")
            }
            try await send(up, to: client)
        } catch {
            throw IOSSimulatorInputPlan.unknownOutcome(error)
        }
    }

    private func openHome(style: IOSSystemNavigationStyle) async throws {
        switch style {
        case .edgeGesture:
            try await bottomEdgeGesture(
                from: CGPoint(x: 0.5, y: 0.95),
                to: CGPoint(x: 0.5, y: 0.35),
                movementMilliseconds: 160,
                finalHoldMilliseconds: 0
            )
        case .homeButton:
            try await pressHome()
        }
    }

    private func openAppSwitcher(style: IOSSystemNavigationStyle) async throws {
        switch style {
        case .edgeGesture:
            try await bottomEdgeGesture(
                from: CGPoint(x: 0.5, y: 0.95),
                to: CGPoint(x: 0.5, y: 0.50),
                movementMilliseconds: 350,
                finalHoldMilliseconds: 700
            )
        case .homeButton:
            try await pressHome()
            do {
                try await IOSSimulatorInputPlan.sleep(milliseconds: 120, outcomeKnown: false)
                try await pressHome()
            } catch {
                throw IOSSimulatorInputPlan.unknownOutcome(error)
            }
        }
    }

    private func bottomEdgeGesture(
        from start: CGPoint,
        to end: CGPoint,
        movementMilliseconds: UInt64,
        finalHoldMilliseconds: UInt64
    ) async throws {
        guard let client, let makeMouseEvent else {
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit system edge gestures are unavailable.")
        }
        let steps = max(2, Int((movementMilliseconds + 15) / 16))
        let stepMilliseconds = max(1, movementMilliseconds / UInt64(steps))
        try await sendMouseEvent(
            point: start,
            eventType: 1,
            edge: 3,
            using: makeMouseEvent,
            to: client
        )
        do {
            for index in 1 ... steps {
                try await IOSSimulatorInputPlan.sleep(milliseconds: stepMilliseconds, outcomeKnown: false)
                let progress = Double(index) / Double(steps)
                try await sendMouseEvent(
                    point: CGPoint(
                        x: start.x + (end.x - start.x) * progress,
                        y: start.y + (end.y - start.y) * progress
                    ),
                    eventType: 1,
                    edge: 3,
                    using: makeMouseEvent,
                    to: client
                )
            }
            if finalHoldMilliseconds > 0 {
                let holdSteps = max(1, Int((finalHoldMilliseconds + 49) / 50))
                let holdStepMilliseconds = max(
                    1,
                    finalHoldMilliseconds / UInt64(holdSteps)
                )
                for _ in 0 ..< holdSteps {
                    try await IOSSimulatorInputPlan.sleep(milliseconds: holdStepMilliseconds, outcomeKnown: false)
                    try await sendMouseEvent(
                        point: end,
                        eventType: 1,
                        edge: 3,
                        using: makeMouseEvent,
                        to: client
                    )
                }
            }
            try await sendMouseEvent(
                point: end,
                eventType: 2,
                edge: 3,
                using: makeMouseEvent,
                to: client
            )
        } catch {
            throw IOSSimulatorInputPlan.unknownOutcome(error)
        }
    }

    private func sendMouseEvent(
        point: CGPoint,
        eventType: Int32,
        edge: UInt32,
        using makeMouseEvent: MouseEventFn,
        to client: AnyObject
    ) async throws {
        var point = point
        guard let message = makeMouseEvent(
            &point, nil, 0x32, eventType, 1, 1, edge
        ) else {
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit could not build the system edge gesture.")
        }
        try await send(message, to: client)
    }

    private func touch(
        _ point: CGPoint,
        identifier: UInt32,
        phase: TouchPhase,
        target: UInt32
    ) async throws {
        guard let client,
              let createDigitizer,
              let createFinger,
              let appendEvent,
              let wrapTrackpad
        else {
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit digitizer input is unavailable.")
        }
        let timestamp = mach_absolute_time()
        let touching = phase.isTouching
        guard let parentReference = createDigitizer(
            nil, timestamp, 2, 0, identifier, phase.eventMask, 0,
            point.x, point.y, 0, 0, 0, touching, touching, 0
        ) else {
            throw IOSSimulatorInputPlan.unsupported("IOHID could not build a digitizer event.")
        }
        let parent = parentReference.takeRetainedValue()
        guard let fingerReference = createFinger(
            nil, timestamp, 0, identifier, phase.eventMask,
            point.x, point.y, 0, 0, 0, touching, touching, 0
        ) else {
            throw IOSSimulatorInputPlan.unsupported("IOHID could not build a finger event.")
        }
        let finger = fingerReference.takeRetainedValue()
        appendEvent(parent, finger, 0)
        let message = withExtendedLifetime(parent) {
            wrapTrackpad(Unmanaged.passUnretained(parent as AnyObject).toOpaque())
        }
        guard let message else {
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit rejected the digitizer event.")
        }
        patch(message, target: target)
        try await send(message, to: client)
    }

    private func patch(_ message: UnsafeMutableRawPointer, target: UInt32) {
        message.storeBytes(of: target, toByteOffset: 0x6c, as: UInt32.self)
        let size = malloc_size(message)
        if size >= 0x110 {
            message.storeBytes(of: target, toByteOffset: 0x10c, as: UInt32.self)
        }
        message.storeBytes(of: UInt8(0), toByteOffset: 0x3a, as: UInt8.self)
        message.storeBytes(of: UInt8(0), toByteOffset: 0x3b, as: UInt8.self)
        if size >= 0xdc {
            message.storeBytes(of: UInt8(0), toByteOffset: 0xda, as: UInt8.self)
            message.storeBytes(of: UInt8(0), toByteOffset: 0xdb, as: UInt8.self)
        }
    }

    private func send(
        _ message: UnsafeMutableRawPointer,
        to client: AnyObject
    ) async throws {
        let selector = NSSelectorFromString(
            "sendWithMessage:freeWhenDone:completionQueue:completion:"
        )
        guard let type = object_getClass(client),
              let implementation = class_getMethodImplementation(type, selector)
        else {
            free(message)
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit HID dispatch is unavailable.")
        }
        typealias SendFn = @convention(c) (
            AnyObject,
            Selector,
            UnsafeMutableRawPointer,
            ObjCBool,
            AnyObject?,
            AnyObject?
        ) -> Void
        let sendFunction = unsafeBitCast(implementation, to: SendFn.self)
        let queue = completionQueue
        await withCheckedContinuation { continuation in
            let completion: HIDCompletion = {
                continuation.resume()
            }
            sendFunction(
                client,
                selector,
                message,
                ObjCBool(true),
                queue as AnyObject,
                completion as AnyObject
            )
        }
    }

    private func resolveSymbols() throws {
        if frameworks != nil { return }
        let loaded: IOSSimulatorPrivateFrameworks
        do {
            loaded = try IOSSimulatorPrivateFrameworks.loadActive(includingSimulatorKit: true)
        } catch {
            throw error.trailError(code: .inputUnsupported)
        }
        guard let kitHandle = loaded.simulatorKitHandle else {
            loaded.close()
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit.framework could not be loaded.")
        }
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let parentSymbol = dlsym(defaultHandle, "IOHIDEventCreateDigitizerEvent"),
              let fingerSymbol = dlsym(defaultHandle, "IOHIDEventCreateDigitizerFingerEvent"),
              let appendSymbol = dlsym(defaultHandle, "IOHIDEventAppendEvent"),
              let wrapperSymbol = dlsym(
                  kitHandle,
                  "IndigoHIDMessageForTrackpadEventFromHIDEventRef"
              ),
              let mouseSymbol = dlsym(kitHandle, "IndigoHIDMessageForMouseNSEvent"),
              let buttonSymbol = dlsym(kitHandle, "IndigoHIDMessageForButton"),
              let hidSymbol = dlsym(kitHandle, "IndigoHIDMessageForHIDArbitrary")
        else {
            loaded.close()
            throw IOSSimulatorInputPlan.unsupported("The active Xcode does not expose the required HID symbols.")
        }
        frameworks = loaded
        createDigitizer = unsafeBitCast(parentSymbol, to: CreateDigitizerFn.self)
        createFinger = unsafeBitCast(fingerSymbol, to: CreateFingerFn.self)
        appendEvent = unsafeBitCast(appendSymbol, to: AppendEventFn.self)
        wrapTrackpad = unsafeBitCast(wrapperSymbol, to: TrackpadWrapFn.self)
        makeMouseEvent = unsafeBitCast(mouseSymbol, to: MouseEventFn.self)
        makeButton = unsafeBitCast(buttonSymbol, to: ButtonFn.self)
        makeHID = unsafeBitCast(hidSymbol, to: HIDArbitraryFn.self)
        createPointerService = dlsym(
            kitHandle,
            "IndigoHIDMessageToCreatePointerService"
        ).map { unsafeBitCast($0, to: ServiceFn.self) }
        createMouseService = dlsym(
            kitHandle,
            "IndigoHIDMessageToCreateMouseService"
        ).map { unsafeBitCast($0, to: ServiceFn.self) }
        removePointerService = dlsym(
            kitHandle,
            "IndigoHIDMessageToRemovePointerService"
        ).map { unsafeBitCast($0, to: ServiceFn.self) }
    }

    private func resolveBootedDevice() throws -> NSObject {
        guard let frameworks else {
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit HID frameworks are not loaded.")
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

    private func makeClient(device: NSObject) throws -> AnyObject {
        guard let clientClass = NSClassFromString(
            "_TtC12SimulatorKit24SimDeviceLegacyHIDClient"
        ) else {
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit HID client is unavailable.")
        }
        let allocSelector = NSSelectorFromString("alloc")
        guard let metaclass = object_getClass(clientClass),
              let allocImplementation = class_getMethodImplementation(
                  metaclass,
                  allocSelector
              )
        else {
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit HID client cannot be allocated.")
        }
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> AnyObject?
        let allocFunction = unsafeBitCast(allocImplementation, to: AllocFn.self)
        guard let allocated = allocFunction(clientClass, allocSelector) else {
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit HID client allocation failed.")
        }
        let initSelector = NSSelectorFromString("initWithDevice:error:")
        guard let initImplementation = class_getMethodImplementation(
            clientClass,
            initSelector
        ) else {
            throw IOSSimulatorInputPlan.unsupported("SimulatorKit HID client initializer is unavailable.")
        }
        typealias InitFn = @convention(c) (
            AnyObject,
            Selector,
            AnyObject,
            AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> AnyObject?
        let initFunction = unsafeBitCast(initImplementation, to: InitFn.self)
        var error: NSError?
        guard let result = initFunction(allocated, initSelector, device, &error) else {
            throw TrailError(
                code: .inputUnsupported,
                message: "SimulatorKit could not initialize HID for this device."
            )
        }
        return result
    }

    private func newTouchIdentifier() -> UInt32 {
        nextTouchIdentifier &+= 1
        if nextTouchIdentifier == 0 { nextTouchIdentifier = 1 }
        return nextTouchIdentifier
    }
}
