import Foundation
import TrailRuntime

/// What a freshly opened generation reports: the transport it rides on, the RSD services the
/// device advertises over the tunnel and the lock state read right after the handshake.
public struct IOSDeviceGenerationInfo: Sendable, Hashable {
    public let transport: DeviceTransport
    public let rsdPort: Int
    public let services: [String]
    public let lockState: DeviceLockState?

    public init(transport: DeviceTransport, rsdPort: Int, services: [String], lockState: DeviceLockState?) {
        self.transport = transport
        self.rsdPort = rsdPort
        self.services = services
        self.lockState = lockState
    }
}

/// Why a generation could not be opened or answered.
public enum IOSDeviceGenerationFailure: Error, Sendable, Hashable {
    /// No pairing record, or the device refused the pairing (trust dialog not answered).
    case untrusted(String)
    /// The device refused the developer session because it is locked.
    case locked(String)
    /// usbmuxd does not list the device over the requested transport.
    case notFound(String)
    /// The tunnel or the developer services are not reachable (dropped link, timeout).
    case unavailable(String)
    case other(String)

    public var message: String {
        switch self {
        case let .untrusted(message), let .locked(message), let .notFound(message),
             let .unavailable(message), let .other(message):
            message
        }
    }
}

/// What a live generation pushes, on its own thread, without being asked.
public enum IOSDeviceGenerationEvent: Sendable, Hashable {
    /// The lock state may have changed: read `lockState()` again.
    case lockChanged
    /// A round trip over the tunnel failed: the generation is dead (`isAlive` is `false`).
    case tunnelLost
    /// A best-effort step failed (the lock read, the lock-state subscription); for the debug log.
    case issue(String)
}

/// One session generation on a physical iPhone: CoreDeviceProxy → userspace tunnel → RSD,
/// bound to the one transport it was opened on. The FFI sits behind this protocol so the Session
/// logic is tested with fakes.
public protocol IOSDeviceGeneration: Sendable {
    var info: IOSDeviceGenerationInfo { get }
    /// Functional round trip over the tunnel; throws `IOSDeviceGenerationFailure`.
    func ping() async throws
    /// The lock state known now, without a device round trip; `nil` when it could not be read.
    func lockState() -> DeviceLockState?
    /// Whether no round trip over the tunnel has failed yet; read without a device round trip.
    var isAlive: Bool { get }
    /// Reads what the iPhone's media server runs, without starting or stopping anything.
    func mediaStatus() async throws -> IOSDeviceMediaStatus
    /// Starts the VIDEO-ONLY screen stream for `clientSessionID`. `timeout` is how long the device keeps
    /// the session when this daemon dies without stopping it. `events` is called from the generation's
    /// own thread until the stream's `close()` returns; it must not block.
    func openStream(
        clientSessionID: UUID,
        timeout: Duration,
        events: @escaping @Sendable (IOSDeviceStreamEvent) -> Void
    ) async throws -> any IOSDeviceStream
    /// Stops the streams of one client session (an orphan of an earlier daemon of ours), never any
    /// other session's. Throws `IOSDeviceMediaFailure` when the stop is not confirmed.
    func stopMediaSession(clientSessionID: UUID) async throws
    /// The screen size and scale lockdown reports, read once per generation and cached. Throws
    /// `IOSDeviceGenerationFailure`.
    func displayInfo() async throws -> IOSDeviceDisplayInfo
    /// A PNG of the screen from the device's screen-capture service (no media session starts, so the
    /// microphone stays free). Throws `IOSDeviceMediaFailure`.
    func captureScreenshotPNG() async throws -> Data
    /// One touch phase on the main touchscreen, returning after the HID send completed (no media session
    /// starts, so the microphone stays free). Throws `IOSDeviceInputFailure`.
    func touch(phase: IOSDeviceTouchPhase, point: IOSDevicePanelPoint) async throws
    /// One multi-touch HID frame (1...5 contacts) on the main touchscreen, returning after the HID send
    /// completed (no media session starts, so the microphone stays free). Throws `IOSDeviceInputFailure`.
    func sendTouchContacts(_ contacts: [IOSDeviceTouchContact]) async throws
    /// One sample of a contact on Indigo's digitizer, marked with the screen edge it began on, returning after the
    /// send completed (no media session starts). This is the only way to make a system edge gesture (Home, App
    /// Switcher, Notification and Control Center): the touchscreen report carries no edge. Throws
    /// `IOSDeviceInputFailure`.
    func digitizer(phase: IOSDeviceDigitizerPhase, point: IOSDevicePanelPoint, edge: IOSDeviceScreenEdge) async throws
    /// One button edge through Indigo (Home, Lock, volume, Action), returning after the send completed.
    /// Throws `IOSDeviceInputFailure`.
    func button(_ button: IOSDeviceButtonUsage, edge: IOSDeviceInputEdge) async throws
    /// One keyboard key edge through Indigo (HID keyboard page usage). Throws `IOSDeviceInputFailure`.
    func key(usage: UInt16, edge: IOSDeviceInputEdge) async throws
    /// One keyboard chord through the Universal Control virtual keyboard (HID keyboard page usages, modifiers first): the
    /// usages are pressed in order and released in reverse. This is the keyboard VoiceOver reads; Indigo's `key` is not.
    /// Blocks up to 5 s. Throws `IOSDeviceInputFailure`.
    func keyChord(_ usages: [UInt16]) async throws
    /// Reads the orientation, or turns the device 90 degrees first (`devicecontrol`). Throws
    /// `IOSDeviceInputFailure`.
    func orientation(_ request: IOSDeviceOrientationRequest) async throws -> IOSDeviceOrientationState
    /// Closes the tunnel. Idempotent; no event is delivered after it returns.
    func close() async
}

public extension IOSDeviceGeneration {
    func sendTouchContacts(_ contacts: [IOSDeviceTouchContact]) async throws {
        throw IOSDeviceInputFailure.unavailable("Multi-touch is not supported by this generation.")
    }

    func keyChord(_ usages: [UInt16]) async throws {
        throw IOSDeviceInputFailure.unavailable("Keyboard chords are not supported by this generation.")
    }
}

/// Opens generations; the FFI-backed one lives in `TrailIOSDeviceIDevice`.
public protocol IOSDeviceGenerationOpening: Sendable {
    /// Opens a generation over exactly `transport`. `events` is called from the generation's own
    /// thread until `close()` returns; it must not block.
    func open(
        udid: String,
        transport: DeviceTransport,
        events: @escaping @Sendable (IOSDeviceGenerationEvent) -> Void
    ) async throws -> any IOSDeviceGeneration
}

/// Wire format of the library's JSON answers, decoded here so it is tested without the device.
public enum IOSDeviceGenerationJSON {
    private struct OpenReply: Decodable {
        struct Info: Decodable {
            let transport: String
            let rsdPort: Int
            let services: [String]
            let lock: String
        }

        let ok: Bool
        let info: Info?
        let error: ErrorBody?
    }

    private struct PingReply: Decodable {
        let ok: Bool
        let elapsedMs: Int?
        let error: ErrorBody?
    }

    private struct ErrorBody: Decodable {
        let kind: String
        let message: String
    }

    public static func decodeOpen(_ data: Data) throws -> IOSDeviceGenerationInfo {
        let reply: OpenReply
        do {
            reply = try JSONDecoder().decode(OpenReply.self, from: data)
        } catch {
            throw IOSDeviceGenerationFailure.other("The session reply could not be read.")
        }
        guard reply.ok, let info = reply.info else {
            throw failure(reply.error, fallback: "The session reply carried no information.")
        }
        guard let transport = DeviceTransport(rawValue: info.transport) else {
            throw IOSDeviceGenerationFailure.other("The session reply named an unknown transport.")
        }
        return IOSDeviceGenerationInfo(
            transport: transport,
            rsdPort: info.rsdPort,
            services: info.services,
            lockState: lockState(named: info.lock)
        )
    }

    /// Returns the round trip in milliseconds.
    @discardableResult
    public static func decodePing(_ data: Data) throws -> Int {
        let reply: PingReply
        do {
            reply = try JSONDecoder().decode(PingReply.self, from: data)
        } catch {
            throw IOSDeviceGenerationFailure.other("The ping reply could not be read.")
        }
        guard reply.ok, let elapsed = reply.elapsedMs else {
            throw failure(reply.error, fallback: "The ping reply carried no answer.")
        }
        return elapsed
    }

    /// The library's integer lock state (0 unknown, 1 unlocked, 2 locked).
    public static func lockState(code: Int32) -> DeviceLockState? {
        switch code {
        case 1: .unlocked
        case 2: .locked
        default: nil
        }
    }

    /// The library's event code (1 lock changed, 2 tunnel lost, 3 issue with its detail); `nil`
    /// for an unknown one.
    public static func event(code: Int32, detail: String?) -> IOSDeviceGenerationEvent? {
        switch code {
        case 1: .lockChanged
        case 2: .tunnelLost
        case 3: .issue(detail ?? "unspecified")
        default: nil
        }
    }

    static func lockState(named name: String) -> DeviceLockState? {
        switch name {
        case "unlocked": .unlocked
        case "locked": .locked
        default: nil
        }
    }

    private static func failure(_ body: ErrorBody?, fallback: String) -> IOSDeviceGenerationFailure {
        let message = body?.message ?? fallback
        switch body?.kind {
        case "untrusted": return .untrusted(message)
        case "locked": return .locked(message)
        case "not_found": return .notFound(message)
        case "unavailable": return .unavailable(message)
        default: return .other(message)
        }
    }
}
