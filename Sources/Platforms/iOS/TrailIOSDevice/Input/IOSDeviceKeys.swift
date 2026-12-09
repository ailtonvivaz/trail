import Foundation
import TrailRuntime

/// One edge of a button or key sent through Indigo.
public enum IOSDeviceInputEdge: Int32, Sendable, Hashable {
    case down = 0
    case up = 1
    case cancel = 2
}

/// A button as Indigo addresses it: HID usage page and usage.
public struct IOSDeviceButtonUsage: Sendable, Hashable {
    public let page: UInt16
    public let usage: UInt16

    public init(page: UInt16, usage: UInt16) {
        self.page = page
        self.usage = usage
    }

    /// Consumer page usages confirmed on iOS 27 (idevice `HardwareButton`, DeviceControl).
    public static let home = Self(page: 0x0C, usage: 0x40)
    public static let lock = Self(page: 0x0C, usage: 0x30)
    public static let volumeUp = Self(page: 0x0C, usage: 0xE9)
    public static let volumeDown = Self(page: 0x0C, usage: 0xEA)
    /// The Action button (DeviceControl's `DC_BUTTON_ACTION`, Telephony page).
    public static let action = Self(page: 0x0B, usage: 0x2D)

    /// The usage of a Trail hardware button, or `nil` when Indigo has none for it (Camera Control).
    public init?(_ button: HardwareButton) {
        switch button {
        case .volumeUp: self = .volumeUp
        case .volumeDown: self = .volumeDown
        case .power: self = .lock
        case .action: self = .action
        case .cameraControl: return nil
        }
    }
}

/// What the device control service answers: the orientation now and the last upright or landscape one.
public struct IOSDeviceOrientationState: Sendable, Hashable {
    public let orientation: DevicePhysicalOrientation
    /// The last orientation that was not flat: what the UI follows while the device lies face up.
    public let nonFlatOrientation: DevicePhysicalOrientation
    /// The user's rotation lock (Control Center).
    public let locked: Bool

    public init(orientation: DevicePhysicalOrientation, nonFlatOrientation: DevicePhysicalOrientation, locked: Bool) {
        self.orientation = orientation
        self.nonFlatOrientation = nonFlatOrientation
        self.locked = locked
    }
}

/// Reads the orientation, turns the device 90 degrees, or sets it to a held orientation in one request.
public enum IOSDeviceOrientationRequest: Int32, Sendable, Hashable {
    case read = 0
    /// Counter-clockwise.
    case turnLeft = 1
    /// Clockwise.
    case turnRight = 2
    /// To that held orientation (`devicectl device orientation set`), whatever the device has now.
    case setPortrait = 3
    case setPortraitUpsideDown = 4
    case setLandscapeLeft = 5
    case setLandscapeRight = 6

    /// The request that sets `orientation`; nil for a flat or unknown one (the device is never set face up or down).
    public init?(setting orientation: DevicePhysicalOrientation) {
        switch orientation {
        case .portrait: self = .setPortrait
        case .portraitUpsideDown: self = .setPortraitUpsideDown
        case .landscapeLeft: self = .setLandscapeLeft
        case .landscapeRight: self = .setLandscapeRight
        case .faceUp, .faceDown, .unknown: return nil
        }
    }
}

/// Text into HID keyboard usages (page 0x07) for an iPhone whose hardware keyboard layout is U.S./ABC,
/// ported from DeviceControl's `KeyMap`. Accented Latin letters go through Option dead keys (⌥E é, ⌥` à,
/// ⌥I â, ⌥N ã, ⌥U ü, ⌥C ç); the Indigo keyboard never puts iOS in "hardware keyboard" mode, so the software
/// keyboard stays on screen.
public enum IOSDeviceKeyMap {
    public static let leftShift: UInt16 = 0xE1
    public static let leftOption: UInt16 = 0xE2

    /// One key press: modifiers held around a key.
    public struct Stroke: Sendable, Hashable {
        public let modifiers: [UInt16]
        public let usage: UInt16

        public init(modifiers: [UInt16] = [], usage: UInt16) {
            self.modifiers = modifiers
            self.usage = usage
        }
    }

    /// A named key with `modifiers` held around it, in `InputKeyModifier.allCases` order.
    public static func stroke(for key: InputKey, modifiers: Set<InputKeyModifier>) -> Stroke {
        Stroke(modifiers: InputKeyModifier.ordered(modifiers).map(\.hidUsage), usage: usage(of: key))
    }

    /// The usage of a named key.
    public static func usage(of key: InputKey) -> UInt16 {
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

    /// The strokes of `text`, or the first character that has none (emoji, a script other than Latin).
    public static func strokes(for text: String) -> Result<[Stroke], UntypeableCharacter> {
        var all: [Stroke] = []
        for character in text {
            guard let more = strokes(for: character) else { return .failure(UntypeableCharacter(character: character)) }
            all.append(contentsOf: more)
        }
        return .success(all)
    }

    public struct UntypeableCharacter: Error, Sendable, Hashable {
        public let character: Character
    }

    /// The strokes that produce `character`, or `nil` when the U.S. layout cannot type it.
    public static func strokes(for character: Character) -> [Stroke]? {
        // "\r\n" is one Character in Swift: one Return.
        if character == "\r\n" { return [Stroke(usage: 0x28)] }
        if let (usage, shift) = usage(for: character) {
            return [Stroke(modifiers: shift ? [leftShift] : [], usage: usage)]
        }
        if character == "ç" { return [Stroke(modifiers: [leftOption], usage: 0x06)] }
        if character == "Ç" { return [Stroke(modifiers: [leftOption, leftShift], usage: 0x06)] }
        let decomposed = Array(String(character).decomposedStringWithCanonicalMapping.unicodeScalars)
        guard decomposed.count == 2,
              let (baseUsage, baseShift) = usage(for: Character(decomposed[0]))
        else { return nil }
        let deadKey: UInt16? = switch decomposed[1].value {
        case 0x301: 0x08 // acute: ⌥E
        case 0x300: 0x35 // grave: ⌥`
        case 0x302: 0x0C // circumflex: ⌥I
        case 0x303: 0x11 // tilde: ⌥N
        case 0x308: 0x18 // diaeresis: ⌥U
        default: nil
        }
        guard let deadKey else { return nil }
        return [
            Stroke(modifiers: [leftOption], usage: deadKey),
            Stroke(modifiers: baseShift ? [leftShift] : [], usage: baseUsage),
        ]
    }

    /// ASCII character → (usage, needs shift).
    static func usage(for character: Character) -> (usage: UInt16, shift: Bool)? {
        guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first, scalar.isASCII else {
            return nil
        }
        let value = UInt16(scalar.value)
        switch scalar {
        case "a" ... "z": return (0x04 + value - 97, false)
        case "A" ... "Z": return (0x04 + value - 65, true)
        case "1" ... "9": return (0x1E + value - 49, false)
        case "0": return (0x27, false)
        default: break
        }
        return symbols[character].map { (usage: $0.0, shift: $0.1) }
    }

    private static let symbols: [Character: (UInt16, Bool)] = [
        "\n": (0x28, false), "\r": (0x28, false), "\t": (0x2B, false), " ": (0x2C, false),
        "-": (0x2D, false), "_": (0x2D, true), "=": (0x2E, false), "+": (0x2E, true),
        "[": (0x2F, false), "{": (0x2F, true), "]": (0x30, false), "}": (0x30, true),
        "\\": (0x31, false), "|": (0x31, true), ";": (0x33, false), ":": (0x33, true),
        "'": (0x34, false), "\"": (0x34, true), "`": (0x35, false), "~": (0x35, true),
        ",": (0x36, false), "<": (0x36, true), ".": (0x37, false), ">": (0x37, true),
        "/": (0x38, false), "?": (0x38, true),
        "!": (0x1E, true), "@": (0x1F, true), "#": (0x20, true), "$": (0x21, true),
        "%": (0x22, true), "^": (0x23, true), "&": (0x24, true), "*": (0x25, true),
        "(": (0x26, true), ")": (0x27, true),
    ]
}

extension IOSDeviceGenerationJSON {
    private struct OrientationReply: Decodable {
        struct ErrorBody: Decodable {
            let kind: String
            let message: String
        }

        let ok: Bool
        let orientation: String?
        let nonFlatOrientation: String?
        let locked: Bool?
        let error: ErrorBody?
    }

    /// The answer of one orientation request; throws `IOSDeviceInputFailure`.
    public static func decodeOrientation(_ data: Data) throws -> IOSDeviceOrientationState {
        let reply: OrientationReply
        do {
            reply = try JSONDecoder().decode(OrientationReply.self, from: data)
        } catch {
            throw IOSDeviceInputFailure.other("The orientation reply could not be read.")
        }
        guard reply.ok else {
            // Same error body as a touch.
            try decodeTouchAck(data)
            throw IOSDeviceInputFailure.other("The orientation was not confirmed.")
        }
        guard let orientation = reply.orientation else {
            throw IOSDeviceInputFailure.other("The orientation reply carried no orientation.")
        }
        let current = DevicePhysicalOrientation(rawValue: orientation) ?? .unknown
        return IOSDeviceOrientationState(
            orientation: current,
            nonFlatOrientation: reply.nonFlatOrientation.flatMap(DevicePhysicalOrientation.init(rawValue:)) ?? current,
            locked: reply.locked ?? false
        )
    }
}
