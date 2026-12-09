import Foundation
import TrailAndroidEmulatorControl
import TrailAndroidShared
import TrailRuntime

/// Where the Emulator's touch injection lands: the native panel buffer (the digitizer), whatever
/// the interface or the device is turned to (measured on Emulator 37.2: a tap on the native pixel
/// of the search bar opens search with the interface at ROTATION_90 and with the device turned).
/// The coordinates sent are in the Emulator's own touch space (`AndroidEmulatorTouchPanel`), which
/// the guest stretches over the lit panel: the cover of a folded foldable is not that space.
struct AndroidEmulatorInputLayout: Sendable, Hashable {
    /// The lit panel's native size (portrait on a phone): the screen's shape.
    let nativeWidth: Int
    let nativeHeight: Int
    /// The interface's `Surface.ROTATION_*`.
    let surfaceRotation: Int
    /// The span of `sendTouch`'s coordinates over the native panel; the native size when the
    /// Emulator's panel is unknown.
    let touchWidth: Int
    let touchHeight: Int

    /// From the upright geometry (`dumpsys display`, turned with the interface), its rotation and
    /// the Emulator's touch space.
    init(uprightGeometry: ScreenGeometry, surfaceRotation: Int, touchPanel: AndroidEmulatorTouchPanel? = nil) throws {
        guard let upright = uprightGeometry.pixelSize else {
            throw TrailError(code: .deviceNotReady, message: "The Android display has no pixel size yet.")
        }
        let turned = surfaceRotation % 2 == 1
        self.init(
            nativeWidth: turned ? upright.height : upright.width,
            nativeHeight: turned ? upright.width : upright.height,
            surfaceRotation: surfaceRotation,
            touchPanel: touchPanel
        )
    }

    init(nativeWidth: Int, nativeHeight: Int, surfaceRotation: Int, touchPanel: AndroidEmulatorTouchPanel? = nil) {
        self.nativeWidth = nativeWidth
        self.nativeHeight = nativeHeight
        self.surfaceRotation = surfaceRotation
        touchWidth = touchPanel?.width ?? nativeWidth
        touchHeight = touchPanel?.height ?? nativeHeight
    }

    /// The `sendTouch` coordinate of a point normalized in the upright interface. The interface is
    /// the native buffer turned `(4 - rotation)` quarter turns clockwise; each is undone
    /// counter-clockwise, then the native point is put in the Emulator's touch space.
    func touchCoordinate(of point: NormalizedPoint) -> (x: Int, y: Int) {
        var x = point.x
        var y = point.y
        let contentRotation = (4 - surfaceRotation % 4) % 4
        for _ in 0 ..< contentRotation {
            (x, y) = (y, 1 - x)
        }
        let touchX = min(max(Int((x * Double(touchWidth)).rounded(.down)), 0), touchWidth - 1)
        let touchY = min(max(Int((y * Double(touchHeight)).rounded(.down)), 0), touchHeight - 1)
        return (touchX, touchY)
    }
}

/// Touch and keyboard input injected by the Emulator over the Session's gRPC connection, for a
/// Session whose Runner cannot start yet (a locked device, the boot): the user, or an agent the
/// user gave the PIN to, unlocks the device through Trail's mirror. The Runner remains the input
/// path once it is ready. Nothing runs in the guest, and no mirror needs to be open.
struct AndroidEmulatorInputDriver: Sendable {
    let input: @Sendable () throws -> any AndroidEmulatorInputting
    let layout: @Sendable () async throws -> AndroidEmulatorInputLayout
    let clock: any RuntimeClock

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
            let layout = try await layout()
            try await touch(at: point, pressed: true, layout: layout)
            try await sleep(duration.milliseconds * 1_000_000)
            try await touch(at: point, pressed: false, layout: layout)
        case let .swipe(from, to, duration):
            let layout = try await layout()
            try await touch(at: from, pressed: true, layout: layout)
            try await move(from: from, to: to, nanoseconds: duration.milliseconds * 1_000_000, layout: layout)
            try await touch(at: to, pressed: false, layout: layout)
        case let .drag(from, to, holdDuration, moveDuration):
            let layout = try await layout()
            try await touch(at: from, pressed: true, layout: layout)
            try await sleep(holdDuration.milliseconds * 1_000_000)
            try await move(from: from, to: to, nanoseconds: moveDuration.milliseconds * 1_000_000, layout: layout)
            try await touch(at: to, pressed: false, layout: layout)
        case let .typeFocused(text):
            guard !text.isEmpty else { return }
            try Self.requireTranslatable(text)
            try await input().sendKey(.text(text))
        case let .pressKey(key, modifiers):
            if modifiers.isEmpty {
                try await input().sendKey(.press(Self.keyName(for: key)))
            } else {
                try await chord(modifiers: Self.modifierNames(for: modifiers), key: Self.keyName(for: key))
            }
        case .home:
            try await input().sendKey(.press("GoHome"))
        case .back:
            try await input().sendKey(.press("GoBack"))
        case .appSwitcher:
            try await input().sendKey(.press("AppSwitch"))
        case .shake:
            throw TrailError(
                code: .internal,
                message: "Shake is dispatched through the emulator sensor, not touch input."
            )
        case let .multiTouch(gesture):
            _ = try await multiTouch(gesture)
        case let .pressButton(button, hold):
            let key = try Self.keyName(for: button)
            try await input().sendKey(.down(key))
            do {
                try await sleep(hold.milliseconds * 1_000_000)
                try await input().sendKey(.up(key))
            } catch {
                // Never leave the key held, even when the hold was interrupted.
                do {
                    try await input().sendKey(.up(key))
                } catch {
                    AndroidLog.input.debug("android_hardware_button_release_failed \(error: error)")
                }
                throw error
            }
        }
    }

    /// One edge of a hardware button press, for a hold a person drives live.
    func perform(_ button: HardwareButton, phase: HardwareButtonPhase) async throws {
        let key = try Self.keyName(for: button)
        try await input().sendKey(phase == .down ? .down(key) : .up(key))
    }

    /// The w3c `KeyboardEvent.key` value the Emulator maps to the Android hardware key
    /// (`KEYCODE_VOLUME_UP` 24, `VOLUME_DOWN` 25, `POWER` 26, `CAMERA` 27). Android has no
    /// Action button.
    static func keyName(for button: HardwareButton) throws -> String {
        switch button {
        case .volumeUp: return "AudioVolumeUp"
        case .volumeDown: return "AudioVolumeDown"
        case .power: return "Power"
        case .cameraControl: return "Camera"
        case .action:
            throw TrailError(
                code: .inputUnsupported,
                message: "This device has no such hardware button.",
                details: [.init(key: "button", value: button.rawValue)]
            )
        }
    }

    /// One frame of a live pointer gesture in one `sendTouch`: every finger of the frame with its
    /// contact `id` as the identifier. A finger that ends or is cancelled goes out with pressure 0
    /// in that frame and is absent from the next. Always through the Emulator, below the guest.
    func perform(_ event: InteractivePointerEvent) async throws {
        let layout = try await layout()
        try await input().sendTouch(Self.touches(for: event, layout: layout), display: 0)
    }

    static func touches(for event: InteractivePointerEvent, layout: AndroidEmulatorInputLayout) -> [AndroidEmulatorTouch] {
        event.contacts.map { contact in
            let pixel = layout.touchCoordinate(of: contact.point)
            let down = contact.phase == .began || contact.phase == .moved
            return AndroidEmulatorTouch(x: pixel.x, y: pixel.y, identifier: Int(contact.id), pressure: down ? 1 : 0)
        }
    }

    /// The w3c `KeyboardEvent.key` value the Emulator translates to the Android key.
    static func keyName(for key: InputKey) -> String {
        switch key {
        case .return: "Enter"
        case .deleteBackward: "Backspace"
        case .tab: "Tab"
        case .escape: "Escape"
        case .space: " "
        case .arrowUp: "ArrowUp"
        case .arrowDown: "ArrowDown"
        case .arrowLeft: "ArrowLeft"
        case .arrowRight: "ArrowRight"
        }
    }

    /// The w3c `KeyboardEvent.key` names of the modifiers, in `InputKeyModifier.allCases` order.
    /// Option is Android's Alt and Command is Meta (the Android meta key).
    static func modifierNames(for modifiers: Set<InputKeyModifier>) -> [String] {
        InputKeyModifier.ordered(modifiers).map { modifier in
            switch modifier {
            case .shift: "Shift"
            case .control: "Control"
            case .option: "Alt"
            case .command: "Meta"
            }
        }
    }

    /// The Emulator translates printable ASCII to keys and drops anything else silently; refuse
    /// it instead of typing part of the text (the Runner, once ready, types any text).
    static func requireTranslatable(_ text: String) throws {
        let untranslatable = text.unicodeScalars.first { !(0x20 ..< 0x7F).contains($0.value) }
        guard let untranslatable else { return }
        throw TrailError(
            code: .inputUnsupported,
            message: "Before the Android Runner is ready, only printable ASCII can be typed.",
            details: [.init(key: "character", value: String(format: "U+%04X", untranslatable.value))]
        )
    }

    private func tap(at point: NormalizedPoint) async throws {
        let layout = try await layout()
        try await touch(at: point, pressed: true, layout: layout)
        try await touch(at: point, pressed: false, layout: layout)
    }

    private func touch(at point: NormalizedPoint, pressed: Bool, layout: AndroidEmulatorInputLayout) async throws {
        let pixel = layout.touchCoordinate(of: point)
        try await input().sendTouch(
            [AndroidEmulatorTouch(x: pixel.x, y: pixel.y, identifier: 0, pressure: pressed ? 1 : 0)],
            display: 0
        )
    }

    private func move(
        from: NormalizedPoint,
        to: NormalizedPoint,
        nanoseconds: UInt64,
        layout: AndroidEmulatorInputLayout
    ) async throws {
        let steps = max(1, Int(nanoseconds / Self.moveStepNanoseconds))
        let stepNanoseconds = nanoseconds / UInt64(steps)
        for step in 1 ... steps {
            try await sleep(stepNanoseconds)
            let progress = Double(step) / Double(steps)
            let point = try NormalizedPoint(
                x: from.x + (to.x - from.x) * progress,
                y: from.y + (to.y - from.y) * progress
            )
            try await touch(at: point, pressed: true, layout: layout)
        }
    }

    func sleep(_ nanoseconds: UInt64) async throws {
        guard nanoseconds > 0 else { return }
        let (deadline, overflow) = clock.now().addingReportingOverflow(nanoseconds)
        try await clock.sleep(untilMonotonicNanoseconds: overflow ? UInt64.max : deadline)
    }
}

extension AndroidEmulatorInputDriver {
    /// A keyboard shortcut as the AVD's hardware keyboard sends it: each modifier down, the key
    /// pressed, the modifiers up in reverse. TalkBack reads its shortcuts this way (D12).
    func chord(modifiers: [String], key: String) async throws {
        let input = try input()
        var pressed: [String] = []
        do {
            for modifier in modifiers {
                try await input.sendKey(.down(modifier))
                pressed.append(modifier)
            }
            try await input.sendKey(.press(key))
        } catch {
            for modifier in pressed.reversed() {
                do {
                    try await input.sendKey(.up(modifier))
                } catch let releaseError {
                    AndroidLog.input.debug("android_emulator_modifier_release_failed \(error: releaseError)")
                }
            }
            throw error
        }
        for modifier in pressed.reversed() {
            try await input.sendKey(.up(modifier))
        }
    }

    /// Several fingers at once through `sendTouch`, one `Touch` per finger with its index as the
    /// identifier (measured in MT0: five reach the guest's multi-touch slots). Returns the touches
    /// it made, one per finger.
    func multiTouch(_ gesture: MultiTouchGesture) async throws -> [PerformedTouch] {
        let layout = try await layout()
        let turned = layout.surfaceRotation % 2 == 1
        let uprightWidth = Double(turned ? layout.nativeHeight : layout.nativeWidth)
        let uprightHeight = Double(turned ? layout.nativeWidth : layout.nativeHeight)
        let plan = try gesture.plan(screenAspectRatio: uprightWidth / uprightHeight)
        let input = try input()
        try await plan.play(
            sleepMilliseconds: { try await sleep($0 &* 1_000_000) },
            send: { points, phase in
                let touches = points.enumerated().map { index, point in
                    let pixel = layout.touchCoordinate(of: point)
                    return AndroidEmulatorTouch(
                        x: pixel.x, y: pixel.y, identifier: index, pressure: phase == .up ? 0 : 1
                    )
                }
                try await input.sendTouch(touches, display: 0)
            }
        )
        return gesture.performedTouches(plan)
    }

    /// Two fingers moved together, a finger's width apart: TalkBack scrolls a page with it.
    /// Internal to the reader's `scroll*` commands; no surface sends multi-finger input (D11).
    func twoFingerSwipe(from: NormalizedPoint, to: NormalizedPoint, nanoseconds: UInt64) async throws {
        let layout = try await layout()
        let gap = 0.08
        func fingers(_ point: NormalizedPoint, pressed: Bool) throws -> [AndroidEmulatorTouch] {
            let left = try NormalizedPoint(x: max(0, point.x - gap / 2), y: point.y)
            let right = try NormalizedPoint(x: min(1, point.x + gap / 2), y: point.y)
            return [left, right].enumerated().map { index, finger in
                let pixel = layout.touchCoordinate(of: finger)
                return AndroidEmulatorTouch(x: pixel.x, y: pixel.y, identifier: index, pressure: pressed ? 1 : 0)
            }
        }
        let input = try input()
        try await input.sendTouch(fingers(from, pressed: true), display: 0)
        let steps = max(1, Int(nanoseconds / Self.moveStepNanoseconds))
        let stepNanoseconds = nanoseconds / UInt64(steps)
        for step in 1 ... steps {
            try await sleep(stepNanoseconds)
            let progress = Double(step) / Double(steps)
            let point = try NormalizedPoint(
                x: from.x + (to.x - from.x) * progress,
                y: from.y + (to.y - from.y) * progress
            )
            try await input.sendTouch(fingers(point, pressed: true), display: 0)
        }
        try await input.sendTouch(fingers(to, pressed: false), display: 0)
    }
}
