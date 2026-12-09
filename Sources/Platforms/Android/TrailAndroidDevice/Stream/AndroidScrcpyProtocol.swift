import Foundation
import TrailRuntime

/// The Trail-owned subset of the scrcpy video/control wire protocol, as the pinned 5.0.1 server speaks it (the layout is unchanged since 4.0).
public enum AndroidScrcpyProtocol {
    public static let serverVersion = "5.0.1"
    public static let deviceNameLength = 64
    public static let codecIdentifierLength = 4
    public static let packetHeaderLength = 12
    public static let resetVideoControlMessage = Data([17])
    public static let h264CodecIdentifier = "h264"

    static let sessionPacketFlag: UInt8 = 0x80
    static let configurationPacketFlag: UInt8 = 0x40
    static let keyframePacketFlag: UInt8 = 0x20
    static let packetFlagMask: UInt64 = 0xE000_0000_0000_0000
}

public struct AndroidScrcpyStreamMetadata: Sendable, Hashable {
    public let deviceName: String
    public let codec: ScreenStreamCodec

    public init(deviceName: String, codec: ScreenStreamCodec) {
        self.deviceName = deviceName
        self.codec = codec
    }
}

/// Pixel geometry announced by a scrcpy session packet. A new value denotes a display geometry
/// transition (including rotation); the hub remains responsible for reconciling it with the
/// Runner's point-space geometry and assigning the next stream epoch.
public struct AndroidScrcpySessionGeometry: Sendable, Hashable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let orientation: ScreenOrientation

    public init(pixelWidth: Int, pixelHeight: Int) throws {
        guard pixelWidth > 0, pixelHeight > 0 else {
            throw AndroidScrcpyProtocolError.invalidGeometry(width: pixelWidth, height: pixelHeight)
        }
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        if pixelWidth < pixelHeight {
            orientation = .portrait
        } else if pixelWidth > pixelHeight {
            orientation = .landscape
        } else {
            orientation = .unknown
        }
    }
}

public struct AndroidScrcpyVideoPacket: Sendable, Hashable {
    public let kind: ScreenStreamChunkKind
    public let presentationTimestamp: UInt64
    public let payload: Data

    public init(
        kind: ScreenStreamChunkKind,
        presentationTimestamp: UInt64,
        payload: Data
    ) {
        self.kind = kind
        self.presentationTimestamp = presentationTimestamp
        self.payload = payload
    }
}

public enum AndroidScrcpyParserEvent: Sendable, Hashable {
    case metadata(AndroidScrcpyStreamMetadata)
    case session(AndroidScrcpySessionGeometry)
    case video(AndroidScrcpyVideoPacket)
}

public struct AndroidScrcpyParserLimits: Sendable, Hashable {
    public static let production = Self(
        maximumPayloadBytes: ScreenStreamLimits.maximumPayloadBytes,
        maximumBufferedBytes: ScreenStreamLimits.maximumPayloadBytes + 4_096
    )

    public let maximumPayloadBytes: Int
    public let maximumBufferedBytes: Int

    public init(maximumPayloadBytes: Int, maximumBufferedBytes: Int) {
        self.maximumPayloadBytes = maximumPayloadBytes
        self.maximumBufferedBytes = maximumBufferedBytes
    }
}

public enum AndroidScrcpyProtocolError: Error, Sendable, Hashable {
    case invalidLimits
    case bufferLimitExceeded(limit: Int, attempted: Int)
    case unsupportedCodec(String)
    case invalidDeviceName
    case invalidGeometry(width: Int, height: Int)
    case invalidPayloadSize(size: Int, limit: Int)
}


/// Input the pinned scrcpy server injects from its control socket.
///
/// Layouts are the server's `ControlMessageReader` (big-endian) at tag v5.0.1 (same as v4.0), the version Trail
/// ships (`AndroidScrcpyServerDescriptor`):
/// - INJECT_KEYCODE (0): action u8, keycode i32, repeat i32, metaState i32 — 14 bytes.
/// - INJECT_TEXT (1): length u32, UTF-8 bytes (at most 300).
/// - INJECT_TOUCH_EVENT (2): action u8, pointerId u64, x i32, y i32, screenWidth u16,
///   screenHeight u16, pressure u16 (fixed point, 1.0 = 0xFFFF), actionButton u32, buttons u32
///   — 32 bytes. The server drops a positional event whose screen size is not the size of the
///   video it currently encodes, so the position is in that frame's pixels.
/// - UHID_CREATE (12): id u16, vendorId u16, productId u16, name length u8 + UTF-8 name,
///   report descriptor length u16 + descriptor. The server creates a kernel input device
///   (`/dev/uhid`) that lives as long as the control socket.
/// - UHID_INPUT (13): id u16, report length u16 + report.
/// - UHID_DESTROY (14): id u16.
enum AndroidScrcpyControlMessage: Sendable, Hashable {
    enum KeyAction: UInt8, Sendable, Hashable {
        case down = 0
        case up = 1
    }

    /// `MotionEvent` actions the server forwards unchanged for a finger.
    enum TouchAction: UInt8, Sendable, Hashable {
        case down = 0
        case up = 1
        case move = 2
        case cancel = 3
    }

    /// `KeyEvent` keycodes Trail injects.
    enum Keycode: Int32, Sendable, Hashable {
        case home = 3
        case back = 4
        case dpadUp = 19
        case dpadDown = 20
        case dpadLeft = 21
        case dpadRight = 22
        case altLeft = 57
        case shiftLeft = 59
        case tab = 61
        case space = 62
        case enter = 66
        case delete = 67
        case escape = 111
        case ctrlLeft = 113
        case metaLeft = 117
        case appSwitch = 187
    }

    /// `KeyEvent` meta state bits (`META_*_ON`), the left-hand variants a hardware keyboard sets:
    /// the generic bit and the side bit together, as Android itself reports them.
    enum MetaState {
        static let shift: Int32 = 0x1 | 0x40
        static let alt: Int32 = 0x2 | 0x10
        static let control: Int32 = 0x1000 | 0x2000
        static let meta: Int32 = 0x10_000 | 0x20_000
    }

    /// scrcpy's `POINTER_ID_GENERIC_FINGER`: a touch, not a mouse.
    static let genericFingerPointerID = UInt64.max - 1
    static let maximumTextBytes = 300

    case keycode(action: KeyAction, keycode: Keycode, repeat: Int32 = 0, metaState: Int32 = 0)
    case text(String)
    case uhidCreate(id: UInt16, vendorID: UInt16, productID: UInt16, name: String, reportDescriptor: Data)
    case uhidInput(id: UInt16, report: Data)
    case uhidDestroy(id: UInt16)
    case touch(
        action: TouchAction,
        pointerID: UInt64 = genericFingerPointerID,
        x: Int32,
        y: Int32,
        screenWidth: UInt16,
        screenHeight: UInt16,
        pressure: Double
    )

    func encoded() throws -> Data {
        var data = Data()
        switch self {
        case let .keycode(action, keycode, `repeat`, metaState):
            data.append(0)
            data.append(action.rawValue)
            Self.append(UInt32(bitPattern: keycode.rawValue), to: &data)
            Self.append(UInt32(bitPattern: `repeat`), to: &data)
            Self.append(UInt32(bitPattern: metaState), to: &data)
        case let .text(text):
            let bytes = Data(text.utf8)
            guard !bytes.isEmpty, bytes.count <= Self.maximumTextBytes else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "scrcpy injects 1 through 300 UTF-8 bytes of text per message."
                )
            }
            data.append(1)
            Self.append(UInt32(bytes.count), to: &data)
            data.append(bytes)
        case let .touch(action, pointerID, x, y, screenWidth, screenHeight, pressure):
            guard screenWidth > 0, screenHeight > 0,
                  x >= 0, y >= 0, x < Int32(screenWidth), y < Int32(screenHeight),
                  pressure.isFinite, (0 ... 1).contains(pressure)
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A scrcpy touch must lie inside its video frame with a pressure in 0...1."
                )
            }
            data.append(2)
            data.append(action.rawValue)
            Self.append(pointerID, to: &data)
            Self.append(UInt32(bitPattern: x), to: &data)
            Self.append(UInt32(bitPattern: y), to: &data)
            Self.append(screenWidth, to: &data)
            Self.append(screenHeight, to: &data)
            Self.append(Self.fixedPointPressure(pressure), to: &data)
            Self.append(UInt32(0), to: &data) // actionButton: none for a finger
            Self.append(UInt32(0), to: &data) // buttons: none for a finger
        case let .uhidCreate(id, vendorID, productID, name, reportDescriptor):
            let nameBytes = Data(name.utf8)
            guard nameBytes.count <= Int(UInt8.max), !reportDescriptor.isEmpty,
                  reportDescriptor.count <= Int(UInt16.max)
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A scrcpy UHID device needs a name of at most 255 bytes and a report descriptor."
                )
            }
            data.append(12)
            Self.append(id, to: &data)
            Self.append(vendorID, to: &data)
            Self.append(productID, to: &data)
            data.append(UInt8(nameBytes.count))
            data.append(nameBytes)
            Self.append(UInt16(reportDescriptor.count), to: &data)
            data.append(reportDescriptor)
        case let .uhidInput(id, report):
            guard !report.isEmpty, report.count <= Int(UInt16.max) else {
                throw TrailError(code: .invalidArgument, message: "A scrcpy UHID input report cannot be empty.")
            }
            data.append(13)
            Self.append(id, to: &data)
            Self.append(UInt16(report.count), to: &data)
            data.append(report)
        case let .uhidDestroy(id):
            data.append(14)
            Self.append(id, to: &data)
        }
        return data
    }

    /// Splits `text` into INJECT_TEXT messages of at most 300 UTF-8 bytes, never inside a
    /// character.
    static func textMessages(_ text: String) -> [AndroidScrcpyControlMessage] {
        var messages: [AndroidScrcpyControlMessage] = []
        var chunk = ""
        var chunkBytes = 0
        for character in text {
            let bytes = String(character).utf8.count
            if chunkBytes + bytes > maximumTextBytes, !chunk.isEmpty {
                messages.append(.text(chunk))
                chunk = ""
                chunkBytes = 0
            }
            chunk.append(character)
            chunkBytes += bytes
        }
        if !chunk.isEmpty { messages.append(.text(chunk)) }
        return messages
    }

    /// scrcpy's `sc_float_to_u16fp`: `f * 2^16`, with 1.0 saturating to 0xFFFF.
    static func fixedPointPressure(_ pressure: Double) -> UInt16 {
        let scaled = UInt32(pressure * 65_536)
        return scaled >= 0xFFFF ? 0xFFFF : UInt16(scaled)
    }

    private static func append<Value: FixedWidthInteger>(_ value: Value, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
}
