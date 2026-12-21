import Dispatch
import Foundation
import TrailIOSDeviceFrame
import TrailRuntime

/// How a Session drives the simulator's HID.
///
/// The seam is here, one level below the Session's input contract: `InputConnection` and the rest
/// of `TrailRuntime`'s contracts are shared with Android and do not change, and neither does
/// `IOSSimulatorSessionConnection`'s behaviour. What changes between Xcode versions is only the way
/// an event reaches the guest.
protocol IOSSimulatorInputTransport: Actor {
    /// Pays whatever the transport sets up before its first event. `multiPanel` is an iPhone Duo,
    /// whose touches have to name a panel.
    func prepare(multiPanel: Bool) async throws

    func perform(
        _ action: PhysicalInputAction,
        geometry: ScreenGeometry,
        onDispatchStart: @escaping @Sendable () async -> Void
    ) async throws -> PlatformActionResult

    /// A live gesture: `began` once, then `moved`/`ended`/`cancelled` in sequence. `panel` on
    /// `began` is the display the gesture lands on (`IOSSimulatorInputPlan.interactivePointerDisplay`):
    /// its `contentRotation` maps the upright point to the native digitizer, and a multi-panel
    /// device's touches name it. Later phases pass `nil` and stay on the `began` display.
    /// `voiceOverReadsTouch` on `began`: VoiceOver is on, and it reads a finger at rest (a tap) only
    /// from the digitizer path, so a one-finger gesture lands there.
    func performInteractivePointer(
        _ event: InteractivePointerEvent,
        panel: ScreenDisplay?,
        voiceOverReadsTouch: Bool
    ) async throws

    /// One edge of a hardware button press, by the HID usage the device's chrome declares. The
    /// caller owns the hold between `down` and `up`.
    func sendHardwareButton(_ usage: IOSHardwareButtonUsage, phase: HardwareButtonPhase) async throws

    func close() async
}

/// What both transports work out before they touch their own wire: which keys a text becomes,
/// where a point lands in the panel's native buffer, and what the action resolved to.
///
/// This is product logic, not transport: it must not drift between the two.
enum IOSSimulatorInputPlan {
    /// The pause between two keystrokes. Back to back, a React Native field with an input mask
    /// (a controlled TextInput whose JavaScript rewrites the value on every change) lost keys that
    /// arrived while it re-rendered: `fill 12345678909` read "123.456.789-0", then
    /// "124.567.890-9" (a production app); three digits at a time came through whole. At 50 ms
    /// the same field still lost about one key in 55 (2 of 10 CPFs typed into an empty field, the
    /// 2nd and the 7th digit), while one key per command (~1 s apart) lost none in 44; 100 ms is
    /// still faster than a person types.
    static let interKeyMilliseconds: UInt64 = 100

    /// A modifier held around a key, by its HID keyboard usage.
    enum Modifier: UInt32, Sendable, Hashable {
        case control = 0xE0
        case shift = 0xE1
        case option = 0xE2
        case command = 0xE3

        init(_ modifier: InputKeyModifier) {
            self = switch modifier {
            case .shift: .shift
            case .control: .control
            case .option: .option
            case .command: .command
            }
        }
    }

    /// One key press with the modifiers held around it, outermost first.
    struct Keystroke: Sendable, Hashable {
        let usage: UInt32
        let modifiers: [Modifier]

        init(usage: UInt32, modifiers: [Modifier] = []) {
            self.usage = usage
            self.modifiers = modifiers
        }

        init(usage: UInt32, shifted: Bool) {
            self.init(usage: usage, modifiers: shifted ? [.shift] : [])
        }
    }

    static func resolvedPoints(
        for action: PhysicalInputAction,
        geometry: ScreenGeometry
    ) throws -> (start: CGPoint, end: CGPoint) {
        let start: NormalizedPoint?
        let end: NormalizedPoint?
        switch action {
        case let .tap(point), let .doubleTap(point), let .longPress(point, _):
            start = point
            end = point
        case let .swipe(from, to, _), let .drag(from, to, _, _):
            start = from
            end = to
        case .multiTouch:
            // Several fingers: the transport maps each frame's points itself.
            start = nil
            end = nil
        case .typeFocused, .pressKey, .home, .back, .appSwitcher, .shake, .pressButton:
            start = nil
            end = nil
        }
        guard let start else {
            return (CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 0))
        }
        return (
            nativeDigitizerPoint(start, geometry: geometry),
            nativeDigitizerPoint(end ?? start, geometry: geometry)
        )
    }

    /// Digitizer coordinates are normalized in the target panel's native buffer, whatever the
    /// interface orientation; `point` is normalized in the upright viewport.
    static func nativeDigitizerPoint(
        _ point: NormalizedPoint,
        geometry: ScreenGeometry
    ) -> CGPoint {
        digitizerPoint(point, display: geometry.display)
    }

    /// The display a live gesture's touch-down maps through. A multi-panel device: the lit panel.
    /// A single-panel device: the live stream geometry (the frame the person is touching), else
    /// the host's witness of the turn. Never `nil` on a turned device: the digitizer stays native
    /// (portrait) while the interface turns, so a landscape gesture fed upright points drew
    /// somewhere else (iPad Pro 13-inch) while a finite tap, mapped through the same
    /// geometry, landed.
    static func interactivePointerDisplay(
        multiPanelDisplay: ScreenDisplay?,
        liveGeometry: ScreenGeometry?,
        hostWitness: ScreenGeometry?
    ) -> ScreenDisplay? {
        multiPanelDisplay ?? (liveGeometry ?? hostWitness)?.display
    }

    /// The one upright→digitizer conversion for finite and interactive input.
    static func digitizerPoint(_ point: NormalizedPoint, display: ScreenDisplay?) -> CGPoint {
        guard let display else { return CGPoint(x: point.x, y: point.y) }
        let native = display.nativeNormalized(x: point.x, y: point.y)
        return CGPoint(x: native.x, y: native.y)
    }

    static func resolution(
        for action: PhysicalInputAction,
        geometry: ScreenGeometry
    ) -> InputResolution? {
        switch action {
        case let .tap(point), let .doubleTap(point), let .longPress(point, _):
            InputResolution(method: .explicitPoint, point: point, geometry: geometry)
        case let .swipe(from, to, _), let .drag(from, to, _, _):
            InputResolution(
                method: .explicitPoint,
                point: from,
                endPoint: to,
                geometry: geometry
            )
        case .multiTouch, .typeFocused, .pressKey, .home, .back, .appSwitcher, .shake, .pressButton:
            nil
        }
    }

    /// A named key with the modifiers held around it, in `InputKeyModifier.allCases` order.
    static func keystroke(for key: InputKey, modifiers: Set<InputKeyModifier>) -> Keystroke {
        Keystroke(
            usage: usage(for: key),
            modifiers: InputKeyModifier.ordered(modifiers).map(Modifier.init)
        )
    }

    static func usage(for key: InputKey) -> UInt32 {
        switch key {
        case .return: 0x28
        case .escape: 0x29
        case .deleteBackward: 0x2A
        case .tab: 0x2B
        case .space: 0x2C
        case .arrowRight: 0x4F
        case .arrowLeft: 0x50
        case .arrowDown: 0x51
        case .arrowUp: 0x52
        }
    }

    static func keyboardPlan(for text: String) throws -> [Keystroke] {
        var plan: [Keystroke] = []
        // Precomposed form: "é" typed as `e` + U+0301 is the same letter, and one dead key.
        let composed = text.precomposedStringWithCanonicalMapping
        plan.reserveCapacity(composed.unicodeScalars.count)
        for (offset, character) in composed.enumerated() {
            // SwiftUI can submit a vertical text field on Return. Option-Return inserts a
            // line break without leaving the field. Treat CRLF as one break before splitting scalars.
            if character == "\n" || character == "\r" || character == "\r\n" {
                plan.append(keystroke(for: .return, modifiers: [.option]))
                continue
            }
            for scalar in character.unicodeScalars {
                guard let strokes = keystrokes(for: scalar) else {
                    throw untypeable(character, offset: offset)
                }
                plan.append(contentsOf: strokes)
            }
        }
        return plan
    }

    /// The refusal for text the keyboard has no key for. It names the character and where it
    /// is, and the way that does type it: the caller fixes the request instead of guessing, and
    /// the text is never silently dropped or pasted behind their back.
    static func untypeable(_ character: Character, offset: Int) -> TrailError {
        TrailError(
            code: .inputUnsupported,
            message: """
            The iOS keyboard has no key for "\(character)" (character \(offset)), so nothing was \
            typed. Send text the US keyboard types (letters, digits, punctuation and accented \
            Latin letters), or set the value another way (a deep link or the app's own data).
            """,
            details: [
                .init(key: "reason", value: "untypeable_character"),
                .init(key: "unsupportedCharacter", value: String(character)),
                .init(key: "characterOffset", value: String(offset)),
            ]
        )
    }

    private static func keystrokes(for scalar: Unicode.Scalar) -> [Keystroke]? {
        if scalar.isASCII {
            return keystroke(for: UInt8(scalar.value)).map { [$0] }
        }
        return deadKeyStrokes(for: scalar)
    }

    /// Accented Latin letters the way a person types them on a US keyboard: the Option dead key
    /// for the accent, then the base letter (⌥E, E → é). ç has its own key (⌥C).
    static func deadKeyStrokes(for scalar: Unicode.Scalar) -> [Keystroke]? {
        switch scalar {
        case "ç": return [Keystroke(usage: 0x06, modifiers: [.option])]
        case "Ç": return [Keystroke(usage: 0x06, modifiers: [.option, .shift])]
        default: break
        }
        let decomposed = String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars
        guard decomposed.count == 2,
              let base = decomposed.first, base.isASCII,
              let letter = keystroke(for: UInt8(base.value)),
              (0x04 ... 0x1D).contains(letter.usage),
              let mark = decomposed.last
        else { return nil }
        let deadKey: UInt32
        switch mark.value {
        case 0x0301: deadKey = 0x08 // acute, ⌥E
        case 0x0300: deadKey = 0x35 // grave, ⌥`
        case 0x0302: deadKey = 0x0C // circumflex, ⌥I
        case 0x0303: deadKey = 0x11 // tilde, ⌥N
        case 0x0308: deadKey = 0x18 // diaeresis, ⌥U
        default: return nil
        }
        return [Keystroke(usage: deadKey, modifiers: [.option]), letter]
    }

    private static func keystroke(for byte: UInt8) -> Keystroke? {
        if (97 ... 122).contains(byte) {
            return Keystroke(usage: 0x04 + UInt32(byte - 97), shifted: false)
        }
        if (65 ... 90).contains(byte) {
            return Keystroke(usage: 0x04 + UInt32(byte - 65), shifted: true)
        }
        if (49 ... 57).contains(byte) {
            return Keystroke(usage: 0x1E + UInt32(byte - 49), shifted: false)
        }
        if byte == 48 { return Keystroke(usage: 0x27, shifted: false) }
        if byte == 9 { return Keystroke(usage: 0x2B, shifted: false) }
        let punctuation: [UInt8: (UInt32, Bool)] = [
            32: (0x2C, false), 45: (0x2D, false), 95: (0x2D, true),
            61: (0x2E, false), 43: (0x2E, true), 91: (0x2F, false),
            123: (0x2F, true), 93: (0x30, false), 125: (0x30, true),
            92: (0x31, false), 124: (0x31, true), 59: (0x33, false),
            58: (0x33, true), 39: (0x34, false), 34: (0x34, true),
            96: (0x35, false), 126: (0x35, true), 44: (0x36, false),
            60: (0x36, true), 46: (0x37, false), 62: (0x37, true),
            47: (0x38, false), 63: (0x38, true), 33: (0x1E, true),
            64: (0x1F, true), 35: (0x20, true), 36: (0x21, true),
            37: (0x22, true), 94: (0x23, true), 38: (0x24, true),
            42: (0x25, true), 40: (0x26, true), 41: (0x27, true),
        ]
        return punctuation[byte].map { Keystroke(usage: $0.0, shifted: $0.1) }
    }

    static func sleep(milliseconds: UInt64, outcomeKnown: Bool) async throws {
        do {
            try await Task.sleep(nanoseconds: milliseconds * 1_000_000)
        } catch {
            if outcomeKnown { throw error }
            throw unknownOutcome(error)
        }
    }

    static func unsupported(_ message: String) -> TrailError {
        TrailError(code: .inputUnsupported, message: message)
    }

    static func unknownOutcome(_ error: any Error) -> TrailError {
        if let trailError = error as? TrailError, trailError.code == .actionOutcomeUnknown {
            return trailError
        }
        return TrailError(
            code: .actionOutcomeUnknown,
            message: "The HID action began, but its terminal dispatch could not be proven.",
            details: [
                .init(key: "cause", value: (error as? TrailError)?.code.rawValue ?? "internal")
            ]
        )
    }
}

enum IOSSimulatorInputTransportKind: String, Sendable, Hashable, CaseIterable {
    /// The guest `dtuhidd` digitizer service. Only Xcode 27's CoreSimulator ships it.
    case dtuhid
    /// Legacy Indigo HID messages over `SimDeviceLegacyHIDClient`, which both Xcode 26's and
    /// Xcode 27's SimulatorKit export.
    case indigo
}

/// Picks the input transport from an observed fact, never from trial and error.
struct IOSSimulatorInputTransportSelector: Sendable {
    /// Forces a transport, so the one this host would not pick can still be exercised here.
    /// `TRAIL_IOS_INPUT_TRANSPORT=indigo` runs the whole Indigo path on an Xcode 27 machine
    /// without downgrading anything.
    static let overrideEnvironmentKey = "TRAIL_IOS_INPUT_TRANSPORT"

    static var minimumCoreSimulatorVersion: IOSSimulatorVersion {
        IOSSimulatorGuestServices.minimumCoreSimulatorVersion
    }

    enum Reason: String, Sendable, Hashable {
        case overridden
        /// `dtuhidd` is in the host's CoreSimulator and that CoreSimulator is new enough.
        case dtuhiddPresent = "dtuhidd_present"
        /// The host's CoreSimulator has no `dtuhidd`: an Xcode 26-only machine.
        case dtuhiddMissing = "dtuhidd_missing"
        /// `dtuhidd` is on disk but its CoreSimulator predates the version that drives it.
        case coreSimulatorTooOld = "core_simulator_too_old"
    }

    struct Selection: Sendable, Hashable {
        let kind: IOSSimulatorInputTransportKind
        let reason: Reason
        /// The host's CoreSimulator version, when it could be read.
        let coreSimulatorVersion: String?
    }

    var environment: [String: String] = ProcessInfo.processInfo.environment
    var services = IOSSimulatorGuestServices()

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        services: IOSSimulatorGuestServices = IOSSimulatorGuestServices()
    ) {
        self.environment = environment
        self.services = services
    }

    func select() -> Selection {
        let reported = services.coreSimulatorVersionText
        if let override = environment[Self.overrideEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !override.isEmpty
        {
            guard let kind = IOSSimulatorInputTransportKind(rawValue: override.lowercased()) else {
                IOSSimulatorLog.runtime.debug(
                    "\(Self.overrideEnvironmentKey, privacy: .private) is not a transport name; ignoring it."
                )
                return observed(coreSimulatorVersion: reported)
            }
            return Selection(kind: kind, reason: .overridden, coreSimulatorVersion: reported)
        }
        return observed(coreSimulatorVersion: reported)
    }

    private func observed(coreSimulatorVersion reported: String?) -> Selection {
        switch services.availability(of: .digitizer) {
        case .available:
            Selection(kind: .dtuhid, reason: .dtuhiddPresent, coreSimulatorVersion: reported)
        case .missing:
            Selection(kind: .indigo, reason: .dtuhiddMissing, coreSimulatorVersion: reported)
        case .coreSimulatorTooOld:
            Selection(kind: .indigo, reason: .coreSimulatorTooOld, coreSimulatorVersion: reported)
        }
    }
}

enum IOSSimulatorInputTransportFactory {
    static func make(
        udid: String,
        selection: IOSSimulatorInputTransportSelector.Selection =
            IOSSimulatorInputTransportSelector().select()
    ) -> any IOSSimulatorInputTransport {
        IOSSimulatorLog.runtime.notice(
            "iOS Simulator input transport: \(selection.kind, privacy: .public) (\(selection.reason, privacy: .private), CoreSimulator \(selection.coreSimulatorVersion ?? "unknown", privacy: .private))"
        )
        return switch selection.kind {
        case .dtuhid: IOSSimulatorDTUHIDTransport(udid: udid)
        case .indigo: IOSSimulatorIndigoTransport(udid: udid)
        }
    }
}
