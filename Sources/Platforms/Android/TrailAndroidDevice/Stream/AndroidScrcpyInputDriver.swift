import Foundation
import TrailAndroidShared
import TrailRuntime

/// Touch and keyboard input through the scrcpy control socket, for a Session whose Runner cannot
/// start yet (a locked device): the user, or an agent the user gave the PIN to, unlocks the
/// device through Trail's mirror. The Runner remains the input path once it is ready.
///
/// Every operation asks the stream hub for the control channel, starting the scrcpy producer when
/// no mirror started it (an agent driving the CLI or MCP), so input never depends on a viewer.
/// Points are normalized to the screen as shown; they land in the pixels of the frame scrcpy
/// encodes now, the only size its server accepts.
struct AndroidScrcpyInputDriver: Sendable {
    let streamHub: any AndroidScreenStreamHubbing
    let geometry: @Sendable () async throws -> ScreenGeometry
    let clock: any RuntimeClock
    /// Set while TalkBack explores by touch: fingers go through Trail's UHID touch screen, which
    /// TalkBack sees, instead of being injected past it.
    var touchScreen: TouchScreen?

    struct TouchScreen: Sendable {
        let channels: AndroidScrcpyUHIDChannels
        /// The display the fingers land on: its turn maps the picture to the panel.
        let display: ScreenDisplay?
    }

    /// One finger of a frame, in the picture's normalized space.
    struct Finger: Sendable {
        let action: AndroidScrcpyControlMessage.TouchAction
        var pointerID: UInt64 = AndroidScrcpyControlMessage.genericFingerPointerID
        let point: NormalizedPoint
    }

    /// One swipe/drag step, close to a 60 Hz finger.
    static let moveStepNanoseconds: UInt64 = 16_000_000
    static let doubleTapGapNanoseconds: UInt64 = 100_000_000

    func perform(_ action: PhysicalInputAction) async throws {
        switch action {
        case let .tap(point):
            try await tap(at: point)
        case let .doubleTap(point):
            try await tap(at: point)
            try await sleep(Self.doubleTapGapNanoseconds)
            try await tap(at: point)
        case let .longPress(point, duration):
            try await touch(.down, at: point)
            try await hold(at: point, nanoseconds: duration.milliseconds * 1_000_000)
            try await touch(.up, at: point)
        case let .swipe(from, to, duration):
            try await touch(.down, at: from)
            try await move(from: from, to: to, nanoseconds: duration.milliseconds * 1_000_000)
            try await touch(.up, at: to)
        case let .drag(from, to, holdDuration, moveDuration):
            try await touch(.down, at: from)
            try await hold(at: from, nanoseconds: holdDuration.milliseconds * 1_000_000)
            try await move(from: from, to: to, nanoseconds: moveDuration.milliseconds * 1_000_000)
            try await touch(.up, at: to)
        case let .typeFocused(text):
            let messages = AndroidScrcpyControlMessage.textMessages(text)
            guard !messages.isEmpty else { return }
            try await send(messages)
        case let .pressKey(key, modifiers):
            do {
                try await send(Self.keyMessages(for: key, modifiers: modifiers))
            } catch {
                // The chord went out as one batch: a failure part-way may have left modifiers
                // held, so release them (best effort) before surfacing the original error.
                let releases = Self.modifierReleaseMessages(modifiers)
                if !releases.isEmpty {
                    do {
                        try await send(releases)
                    } catch let releaseError {
                        AndroidLog.input.debug(
                            "scrcpy_modifier_release_failed modifiers=\(modifiers.count, privacy: .public) \(error: releaseError)"
                        )
                    }
                }
                throw error
            }
        case .home:
            try await press(.home)
        case .back:
            try await press(.back)
        case .appSwitcher:
            try await press(.appSwitch)
        case let .multiTouch(gesture):
            _ = try await multiTouch(gesture)
        case .shake, .pressButton:
            // A physical device has no sensor or button Trail can drive (`physical_unsupported`
            // is decided by the Session before input gets here).
            throw TrailError(
                code: .internal,
                message: "Shake and hardware buttons never reach the scrcpy control socket."
            )
        }
    }

    /// Several fingers over scrcpy's control socket, one pointer id per finger: the server turns
    /// the first down into ACTION_DOWN and the later ones into ACTION_POINTER_DOWN (and the lifts
    /// likewise), so TalkBack sees fingers on the glass. Returns the touches made, for the mirrors
    /// and the video.
    func multiTouch(_ gesture: MultiTouchGesture) async throws -> [PerformedTouch] {
        let target = try await touchTarget()
        let size = target.videoPixelSize
        let plan = try gesture.plan(screenAspectRatio: Double(size.width) / Double(size.height))
        try await plan.play(
            sleepMilliseconds: { try await sleep($0 &* 1_000_000) },
            send: { points, phase in
                let action: AndroidScrcpyControlMessage.TouchAction = switch phase {
                case .down: .down
                case .move: .move
                case .up: .up
                }
                try await send(
                    points.enumerated().map { Finger(action: action, pointerID: UInt64($0.offset), point: $0.element) },
                    to: target
                )
            }
        )
        return gesture.performedTouches(plan)
    }

    /// One frame of a live pointer gesture over scrcpy's control socket: one touch message per
    /// finger, the contact's `id` as the pointer id. The server turns the first finger down into
    /// ACTION_DOWN, later ones into ACTION_POINTER_DOWN, and the lifts likewise (POINTER_UP, then UP).
    func perform(_ event: InteractivePointerEvent) async throws {
        let target = try await touchTarget()
        guard touchScreen == nil else {
            // A touch screen has no cancel: a cancelled finger lifts.
            return try await send(
                event.contacts.map { contact in
                    let isDown = contact.phase == .began || contact.phase == .moved
                    return Finger(action: isDown ? .move : .up, pointerID: UInt64(contact.id), point: contact.point)
                },
                to: target
            )
        }
        try await target.send(Self.encoded(Self.pointerMessages(for: event, in: target.videoPixelSize)))
    }

    /// The touch messages of an interactive frame. scrcpy cancels the whole stroke, not one
    /// pointer: a frame that lifts every finger with any cancelled is one ACTION_CANCEL; a finger
    /// cancelled while others stay down is lifted (UP) instead. Moves go first so a finger that
    /// moves is reported before another comes down or goes up in the same frame.
    static func pointerMessages(
        for event: InteractivePointerEvent,
        in size: ScreenPixelSize
    ) throws -> [AndroidScrcpyControlMessage] {
        if event.isFinal, event.phase == .cancelled, let first = event.contacts.first {
            return [try touchMessage(.cancel, pointerID: UInt64(first.id), at: first.point, in: size)]
        }
        func action(of contact: InteractivePointerContact) -> AndroidScrcpyControlMessage.TouchAction {
            switch contact.phase {
            case .began: .down
            case .moved: .move
            case .ended, .cancelled: .up
            }
        }
        let ordered = event.contacts.filter { $0.phase == .moved } + event.contacts.filter { $0.phase != .moved }
        return try ordered.map { contact in
            try touchMessage(action(of: contact), pointerID: UInt64(contact.id), at: contact.point, in: size)
        }
    }

    static func keycode(for key: InputKey) -> AndroidScrcpyControlMessage.Keycode {
        switch key {
        case .return: .enter
        case .deleteBackward: .delete
        case .tab: .tab
        case .escape: .escape
        case .space: .space
        case .arrowUp: .dpadUp
        case .arrowDown: .dpadDown
        case .arrowLeft: .dpadLeft
        case .arrowRight: .dpadRight
        }
    }

    /// The modifier's key code and meta state bits.
    static func modifierKey(
        for modifier: InputKeyModifier
    ) -> (keycode: AndroidScrcpyControlMessage.Keycode, meta: Int32) {
        switch modifier {
        case .shift: (.shiftLeft, AndroidScrcpyControlMessage.MetaState.shift)
        case .control: (.ctrlLeft, AndroidScrcpyControlMessage.MetaState.control)
        case .option: (.altLeft, AndroidScrcpyControlMessage.MetaState.alt)
        case .command: (.metaLeft, AndroidScrcpyControlMessage.MetaState.meta)
        }
    }

    /// A key as a hardware keyboard sends it: each modifier down (the meta state grows), the key
    /// down and up carrying the whole meta state, then the modifiers up in reverse. Without
    /// modifiers it is the bare down and up.
    static func keyMessages(
        for key: InputKey,
        modifiers: Set<InputKeyModifier>
    ) -> [AndroidScrcpyControlMessage] {
        let held = InputKeyModifier.ordered(modifiers).map(modifierKey)
        var messages: [AndroidScrcpyControlMessage] = []
        var meta: Int32 = 0
        for modifier in held {
            meta |= modifier.meta
            messages.append(.keycode(action: .down, keycode: modifier.keycode, metaState: meta))
        }
        let code = keycode(for: key)
        messages.append(.keycode(action: .down, keycode: code, metaState: meta))
        messages.append(.keycode(action: .up, keycode: code, metaState: meta))
        for modifier in held.reversed() {
            meta &= ~modifier.meta
            messages.append(.keycode(action: .up, keycode: modifier.keycode, metaState: meta))
        }
        return messages
    }

    /// The modifier-up messages of a chord, in reverse order, for releasing what a failed send may
    /// have left held. Empty without modifiers.
    static func modifierReleaseMessages(
        _ modifiers: Set<InputKeyModifier>
    ) -> [AndroidScrcpyControlMessage] {
        let held = InputKeyModifier.ordered(modifiers).map(modifierKey)
        var meta = held.reduce(Int32(0)) { $0 | $1.meta }
        var messages: [AndroidScrcpyControlMessage] = []
        for modifier in held.reversed() {
            meta &= ~modifier.meta
            messages.append(.keycode(action: .up, keycode: modifier.keycode, metaState: meta))
        }
        return messages
    }

    /// The pixel of `point` in a frame of `size`, clamped inside it.
    static func pixel(of point: NormalizedPoint, in size: ScreenPixelSize) -> (x: Int32, y: Int32) {
        let x = min(max(Int((point.x * Double(size.width)).rounded(.down)), 0), size.width - 1)
        let y = min(max(Int((point.y * Double(size.height)).rounded(.down)), 0), size.height - 1)
        return (Int32(x), Int32(y))
    }

    private func tap(at point: NormalizedPoint) async throws {
        guard touchScreen == nil else {
            try await touch(.down, at: point)
            try await hold(at: point, nanoseconds: AndroidScrcpyUHIDTouchScreen.tapNanoseconds)
            return try await touch(.up, at: point)
        }
        let target = try await controlTarget()
        try await target.send(Self.encoded([
            try Self.touchMessage(.down, at: point, in: target.videoPixelSize),
            try Self.touchMessage(.up, at: point, in: target.videoPixelSize),
        ]))
    }

    /// The control connection a finger goes to, with the touch screen plugged when it needs one.
    private func touchTarget() async throws -> AndroidStreamControlTarget {
        guard let touchScreen else { return try await controlTarget() }
        return try await plug(
            AndroidScrcpyUHIDTouchScreen.create,
            settleNanoseconds: AndroidScrcpyUHIDTouchScreen.settleNanoseconds,
            channels: touchScreen.channels
        )
    }

    /// One frame of fingers: a report of Trail's touch screen, or one injected touch per finger.
    private func send(_ fingers: [Finger], to target: AndroidStreamControlTarget) async throws {
        guard let touchScreen else {
            return try await target.send(Self.encoded(fingers.map {
                try Self.touchMessage($0.action, pointerID: $0.pointerID, at: $0.point, in: target.videoPixelSize)
            }))
        }
        let report = try AndroidScrcpyUHIDTouchScreen.report(fingers.map { finger in
            let (x, y) = touchScreen.display?.nativeNormalized(x: finger.point.x, y: finger.point.y)
                ?? (finger.point.x, finger.point.y)
            return AndroidScrcpyUHIDTouchScreen.Finger(
                id: UInt8(exactly: finger.pointerID) ?? 0,
                isDown: finger.action == .down || finger.action == .move,
                x: x,
                y: y
            )
        })
        try await target.send(Self.encoded([.uhidInput(id: AndroidScrcpyUHIDTouchScreen.id, report: report)]))
    }

    private func touch(
        _ action: AndroidScrcpyControlMessage.TouchAction,
        at point: NormalizedPoint
    ) async throws {
        try await send([Finger(action: action, point: point)], to: try await touchTarget())
    }

    private func move(
        from: NormalizedPoint,
        to: NormalizedPoint,
        nanoseconds: UInt64
    ) async throws {
        let steps = max(1, Int(nanoseconds / Self.moveStepNanoseconds))
        let stepNanoseconds = nanoseconds / UInt64(steps)
        var last = from
        for step in 1 ... steps {
            try await hold(at: last, nanoseconds: stepNanoseconds)
            let progress = Double(step) / Double(steps)
            last = try NormalizedPoint(
                x: from.x + (to.x - from.x) * progress,
                y: from.y + (to.y - from.y) * progress
            )
            try await touch(.move, at: last)
        }
    }

    /// Keeps the finger down at `point`. A wait that ends early (a cancelled action) lifts it
    /// first: nothing else would, and the device would read it as held.
    private func hold(at point: NormalizedPoint, nanoseconds: UInt64) async throws {
        do {
            try await sleep(nanoseconds)
        } catch {
            // Its own task: the lift has to go out although this one is cancelled.
            let lift = await Task { try await touch(.up, at: point) }.result
            if case let .failure(liftError) = lift {
                AndroidLog.input.debug("scrcpy_finger_lift_failed \(error: liftError)")
            }
            throw error
        }
    }

    private func press(_ keycode: AndroidScrcpyControlMessage.Keycode) async throws {
        try await send([
            .keycode(action: .down, keycode: keycode),
            .keycode(action: .up, keycode: keycode),
        ])
    }

    private func send(_ messages: [AndroidScrcpyControlMessage]) async throws {
        try await controlTarget().send(Self.encoded(messages))
    }

    private static func encoded(_ messages: [AndroidScrcpyControlMessage]) throws -> [Data] {
        try messages.map { try $0.encoded() }
    }

    private func controlTarget() async throws -> AndroidStreamControlTarget {
        try await streamHub.controlTarget(declaredGeometry: geometry)
    }

    private func sleep(_ nanoseconds: UInt64) async throws {
        guard nanoseconds > 0 else { return }
        let (deadline, overflow) = clock.now().addingReportingOverflow(nanoseconds)
        try await clock.sleep(untilMonotonicNanoseconds: overflow ? UInt64.max : deadline)
    }

    private static func touchMessage(
        _ action: AndroidScrcpyControlMessage.TouchAction,
        pointerID: UInt64 = AndroidScrcpyControlMessage.genericFingerPointerID,
        at point: NormalizedPoint,
        in size: ScreenPixelSize
    ) throws -> AndroidScrcpyControlMessage {
        guard let width = UInt16(exactly: size.width), let height = UInt16(exactly: size.height) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The scrcpy video frame exceeds the touch event's 16-bit size."
            )
        }
        let pixel = pixel(of: point, in: size)
        return .touch(
            action: action,
            pointerID: pointerID,
            x: pixel.x,
            y: pixel.y,
            screenWidth: width,
            screenHeight: height,
            pressure: action == .up ? 0 : 1
        )
    }

    /// A TalkBack keyboard shortcut typed on Trail's UHID keyboard (`AndroidScrcpyUHIDKeyboard`):
    /// injected keys never reach TalkBack on a physical device. The keyboard is plugged on the
    /// first shortcut of each control connection.
    func sendTalkBackShortcut(
        _ shortcut: AndroidTalkBackShortcut,
        keyboards: AndroidScrcpyUHIDChannels
    ) async throws {
        let reports = try AndroidUHIDKeyboard.reports(for: shortcut)
        let target = try await plugKeyboard(keyboards: keyboards)
        for (index, report) in reports.enumerated() {
            if index > 0 { try await sleep(AndroidScrcpyUHIDKeyboard.reportGapNanoseconds) }
            try await target.send(Self.encoded([.uhidInput(id: AndroidScrcpyUHIDKeyboard.id, report: report)]))
        }
    }

    @discardableResult
    func plugKeyboard(keyboards: AndroidScrcpyUHIDChannels) async throws -> AndroidStreamControlTarget {
        try await plug(
            AndroidScrcpyUHIDKeyboard.create,
            settleNanoseconds: AndroidScrcpyUHIDKeyboard.settleNanoseconds,
            channels: keyboards
        )
    }

    /// Plugs one of Trail's UHID devices into the current control connection if it has none, and
    /// answers that connection. Its input goes to the connection that has the device: a mirror
    /// that reconnects while the device settles gets its own before any input.
    private func plug(
        _ create: AndroidScrcpyControlMessage,
        settleNanoseconds: UInt64,
        channels: AndroidScrcpyUHIDChannels
    ) async throws -> AndroidStreamControlTarget {
        let clock = clock
        var target = try await controlTarget()
        while true {
            let plugged = target
            try await channels.ensureDevice(on: plugged.channel) {
                try await plugged.send(Self.encoded([create]))
                let (deadline, overflow) = clock.now().addingReportingOverflow(settleNanoseconds)
                try await clock.sleep(untilMonotonicNanoseconds: overflow ? UInt64.max : deadline)
            }
            target = try await controlTarget()
            if target.channel == plugged.channel { return target }
        }
    }

    /// Two fingers moved together over scrcpy's control socket: TalkBack scrolls a page with it
    /// (internal to the screen reader's `scroll*` commands). Always injected: a scroll past the
    /// reader is for the app.
    func twoFingerSwipe(from: NormalizedPoint, to: NormalizedPoint, nanoseconds: UInt64) async throws {
        let target = try await controlTarget()
        let gap = 0.08
        func fingers(
            _ action: AndroidScrcpyControlMessage.TouchAction,
            around point: NormalizedPoint
        ) throws -> [AndroidScrcpyControlMessage] {
            let left = try NormalizedPoint(x: max(0, point.x - gap / 2), y: point.y)
            let right = try NormalizedPoint(x: min(1, point.x + gap / 2), y: point.y)
            return [
                try Self.touchMessage(action, pointerID: 0, at: left, in: target.videoPixelSize),
                try Self.touchMessage(action, pointerID: 1, at: right, in: target.videoPixelSize),
            ]
        }
        try await target.send(Self.encoded(try fingers(.down, around: from)))
        let steps = max(1, Int(nanoseconds / Self.moveStepNanoseconds))
        let stepNanoseconds = nanoseconds / UInt64(steps)
        for step in 1 ... steps {
            try await sleep(stepNanoseconds)
            let progress = Double(step) / Double(steps)
            let point = try NormalizedPoint(
                x: from.x + (to.x - from.x) * progress,
                y: from.y + (to.y - from.y) * progress
            )
            try await target.send(Self.encoded(try fingers(.move, around: point)))
        }
        try await target.send(Self.encoded(try fingers(.up, around: to)))
    }
}
