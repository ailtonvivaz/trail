import Foundation
import TrailLogging
import TrailRuntime

// The device-state tools of a physical iPhone: location simulation, the clipboard, appearance/accessibility
// settings and performance sampling. Each one is its own protocol (so a fake implements only what its test
// needs and the apps/logs seams do not grow); `IDeviceGeneration` implements all of them over the Rust library.
// Every method throws `IOSDeviceServiceFailure`. Policy (confirmation, what to put back) is the provider's.

// MARK: Location

/// Location simulation over the instruments hub (a developer disk image must be mounted; without one the call is
/// `.unsupported`). The simulation lives on the device only while the generation keeps the connection that set it.
public protocol IOSDeviceLocationServices: Sendable {
    /// Starts the simulation at the coordinates, or moves the running one. Coordinates are range-checked by the
    /// library (`.rejected`).
    func simulateLocation(latitude: Double, longitude: Double) async throws
    /// Ends any simulation, whether this generation holds it or an earlier daemon left it. A device that is not
    /// simulating stays as it is.
    func clearSimulatedLocation() async throws
}

// MARK: Regional

/// What a physical iPhone's lockdown says about language, region and time zone.
public struct IOSDeviceRegionalValues: Sendable, Hashable {
    /// `Language` of `com.apple.international` ("pt-BR"): the first preferred language.
    public let language: String?
    /// `Locale` of `com.apple.international` ("pt_BR"): the region format.
    public let locale: String?
    /// `TimeZone` (global domain): the zone in effect, whether the device set it itself or was told to.
    public let timeZone: String?
    /// `SupportedLocales`: the only values a `Locale` write takes (the device refuses any other, such as `pt_US`);
    /// `nil` when the device did not say.
    public let supportedLocales: [String]?
    /// `SupportedLanguages`: the only values a `Language` write takes (`it`, not `it-IT`); `nil` when not said.
    public let supportedLanguages: [String]?

    public init(
        language: String?,
        locale: String?,
        timeZone: String?,
        supportedLocales: [String]? = nil,
        supportedLanguages: [String]? = nil
    ) {
        self.language = language
        self.locale = locale
        self.timeZone = timeZone
        self.supportedLocales = supportedLocales
        self.supportedLanguages = supportedLanguages
    }
}

/// Language, region and time zone over lockdown (no tunnel); the time zone is only read (iOS ignores a write of it).
/// The device accepting a write is not the system applying it, so the caller reads again. Throws
/// `IOSDeviceServiceFailure`.
public protocol IOSDeviceRegionalServices: Sendable {
    func readRegional() async throws -> IOSDeviceRegionalValues
    /// Writes the values given; `nil` leaves one as it is.
    func writeRegional(language: String?, locale: String?) async throws
}

// MARK: Clipboard

/// What the general pasteboard holds, as far as Trail reads it: text up to 4 MiB inline; anything bigger or
/// promised by its app is counted and never resolved (resolving can stall on a backgrounded app).
public struct IOSDeviceClipboardSnapshot: Sendable, Hashable, Decodable {
    /// The device's monotonic change counter; `nil` when it did not say.
    public let changeCount: Int64?
    public let itemCount: Int
    /// The declared types (UTIs) of the items, deduplicated, in the device's order.
    public let types: [String]
    /// The first text the snapshot carries inline.
    public let text: String?
    /// The pasteboard has text that was promised, not inlined (too large, or its app has not produced it).
    public let textPromised: Bool
    public let promisedCount: Int
    public let errorCount: Int

    public init(
        changeCount: Int64? = nil,
        itemCount: Int = 0,
        types: [String] = [],
        text: String? = nil,
        textPromised: Bool = false,
        promisedCount: Int = 0,
        errorCount: Int = 0
    ) {
        self.changeCount = changeCount
        self.itemCount = itemCount
        self.types = types
        self.text = text
        self.textPromised = textPromised
        self.promisedCount = promisedCount
        self.errorCount = errorCount
    }

    /// Content Trail cannot put back after replacing it with text: anything that is not inline text.
    public var hasContentTextCannotRestore: Bool {
        textPromised || promisedCount > 0 || errorCount > 0
            || types.contains { !Self.textTypes.contains($0) }
    }

    private static let textTypes: Set<String> = ["public.utf8-plain-text", "public.plain-text", "public.text"]
}

public protocol IOSDeviceClipboardServices: Sendable {
    func readClipboard() async throws -> IOSDeviceClipboardSnapshot
    /// Replaces the general pasteboard with `text` (at most 4 MiB; longer is `.rejected`).
    func writeClipboardText(_ text: String) async throws
    /// Opens the change channel: `events` receives `.element` = one `IOSDeviceClipboardSnapshot` (JSON) per change
    /// the device pushes, then `.ended`. Same rules as every channel: it must not block; `close()` ends it.
    func openClipboardChanges(
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel
}

// MARK: Appearance and accessibility settings

/// The settings of the device's configuration service (the one behind Xcode's environment overrides). A closed set:
/// the library refuses a name outside it.
public enum IOSDeviceConfigurationSetting: String, Sendable, Hashable, Codable, CaseIterable {
    case appearance
    case textSize
    case reduceMotion
    case reduceTransparency
    case increaseContrast
    case showBorders
    case colorFilter

    /// Whether the service can read it back. Increase Contrast is write-only, so Trail cannot keep its original
    /// value and does not change it.
    public var isReadable: Bool { self != .increaseContrast }
}

/// Everything the configuration service answered for a read. A value is the setting's wire value as JSON text:
/// `"dark"`, `"medium"`, `true`, `{"enabled":true,"filterType":"Protanopia","intensity":0.5}`.
public struct IOSDeviceConfigurationSnapshot: Sendable, Hashable {
    public let values: [IOSDeviceConfigurationSetting: String]
    /// Settings the device refused or answered in a shape Trail cannot read, with why.
    public let unreadable: [IOSDeviceConfigurationSetting: String]

    public init(
        values: [IOSDeviceConfigurationSetting: String],
        unreadable: [IOSDeviceConfigurationSetting: String] = [:]
    ) {
        self.values = values
        self.unreadable = unreadable
    }
}

public protocol IOSDeviceConfigurationServices: Sendable {
    func readSettings() async throws -> IOSDeviceConfigurationSnapshot
    /// Writes one setting; `valueJSON` is its wire value (`.rejected` when it does not fit the setting).
    func applySetting(_ setting: IOSDeviceConfigurationSetting, valueJSON: String) async throws
}

/// What the restore ledger keeps for one accessibility setting: the raw wire value the device had.
public struct IOSDeviceConfigurationRestore: Sendable, Hashable, Codable {
    public let setting: IOSDeviceConfigurationSetting
    public let valueJSON: String

    public init(setting: IOSDeviceConfigurationSetting, valueJSON: String) {
        self.setting = setting
        self.valueJSON = valueJSON
    }
}

// MARK: Performance

/// One CPU/memory sample (`sysmontap`). Counters the device did not report are `nil`.
public struct IOSDeviceSysmonSample: Sendable, Hashable, Decodable {
    public struct System: Sendable, Hashable, Decodable {
        /// Total CPU load across cores, percent of one core times the core count as the device reports it.
        public let cpuTotalLoad: Double?
        public let enabledCpus: Int?

        public init(cpuTotalLoad: Double? = nil, enabledCpus: Int? = nil) {
            self.cpuTotalLoad = cpuTotalLoad
            self.enabledCpus = enabledCpus
        }
    }

    public struct Process: Sendable, Hashable, Decodable {
        public let pid: UInt32
        public let name: String?
        public let cpuUsage: Double?
        public let physFootprintBytes: UInt64?
        public let residentBytes: UInt64?
        public let virtualBytes: UInt64?
        public let threadCount: Int?
        public let diskReadBytes: UInt64?
        public let diskWrittenBytes: UInt64?

        public init(
            pid: UInt32,
            name: String? = nil,
            cpuUsage: Double? = nil,
            physFootprintBytes: UInt64? = nil,
            residentBytes: UInt64? = nil,
            virtualBytes: UInt64? = nil,
            threadCount: Int? = nil,
            diskReadBytes: UInt64? = nil,
            diskWrittenBytes: UInt64? = nil
        ) {
            self.pid = pid
            self.name = name
            self.cpuUsage = cpuUsage
            self.physFootprintBytes = physFootprintBytes
            self.residentBytes = residentBytes
            self.virtualBytes = virtualBytes
            self.threadCount = threadCount
            self.diskReadBytes = diskReadBytes
            self.diskWrittenBytes = diskWrittenBytes
        }
    }

    /// Microseconds since the unix epoch on the Mac, when the sample was read.
    public let timestampMicros: Int64
    public let system: System
    /// The asked process' row; `nil` when no pid was asked for or the pid is not in the sample.
    public let process: Process?

    public init(timestampMicros: Int64, system: System = System(), process: Process? = nil) {
        self.timestampMicros = timestampMicros
        self.system = system
        self.process = process
    }

    public static func decode(_ element: Data) throws -> IOSDeviceSysmonSample {
        try JSONDecoder().decode(IOSDeviceSysmonSample.self, from: element)
    }
}

/// One frame-rate sample (`graphics.opengl`): Core Animation FPS and GPU memory of the whole device.
public struct IOSDeviceGraphicsSample: Sendable, Hashable, Decodable {
    public let timestampMicros: Int64
    public let fps: Double?
    public let gpuAllocatedBytes: UInt64
    public let gpuInUseBytes: UInt64
    public let gpuDriverInUseBytes: UInt64
    public let gpuBundle: String
    public let recoveryCount: UInt64

    public init(
        timestampMicros: Int64,
        fps: Double?,
        gpuAllocatedBytes: UInt64 = 0,
        gpuInUseBytes: UInt64 = 0,
        gpuDriverInUseBytes: UInt64 = 0,
        gpuBundle: String = "",
        recoveryCount: UInt64 = 0
    ) {
        self.timestampMicros = timestampMicros
        self.fps = fps
        self.gpuAllocatedBytes = gpuAllocatedBytes
        self.gpuInUseBytes = gpuInUseBytes
        self.gpuDriverInUseBytes = gpuDriverInUseBytes
        self.gpuBundle = gpuBundle
        self.recoveryCount = recoveryCount
    }

    public static func decode(_ element: Data) throws -> IOSDeviceGraphicsSample {
        try JSONDecoder().decode(IOSDeviceGraphicsSample.self, from: element)
    }
}

/// CPU/memory and frame-rate sampling over the instruments hub (developer disk image required; without one the
/// open is `.unsupported`). Each source is a channel; `events` receives `.element` = one sample (JSON), then
/// `.ended`, and must not block.
public protocol IOSDevicePerformanceServices: Sendable {
    /// `pid` `nil` samples the system only; otherwise the sample also carries that process' row.
    func openSysmon(
        pid: UInt32?,
        intervalMilliseconds: UInt32,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel

    func openGraphics(
        intervalMilliseconds: UInt32,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel
}

// MARK: Connection

/// The Session connection of a physical iPhone as the device-state tool providers see it: the state tools of its generation.
/// Narrow on purpose: providers borrow it through `DeviceSessionAccess.withPlatformConnection` and
/// never keep it.
public protocol IOSDeviceStateToolsConnection: Sendable {
    /// The apps and processes (to resolve an application to its pid).
    func deviceServices() throws -> any IOSDeviceServices
    func locationServices() throws -> any IOSDeviceLocationServices
    func clipboardServices() throws -> any IOSDeviceClipboardServices
    func configurationServices() throws -> any IOSDeviceConfigurationServices
    func performanceServices() throws -> any IOSDevicePerformanceServices
    func regionalServices() throws -> any IOSDeviceRegionalServices
    /// The device's logs (the VoiceOver speech reader opens the `vot` process's stream).
    func logServices() throws -> any IOSDeviceLogServices
    /// Sends one frame of a VoiceOver gesture (1...5 contacts, in the screen geometry's space): one contact as the plain
    /// touch, two or more as the multi-touch report. Throws `IOSDeviceInputFailure`.
    func sendTouchContacts(_ contacts: [IOSDeviceTouchContact]) async throws
    /// Sends one VoiceOver keyboard chord (HID keyboard page usages, modifiers first) through the Universal Control
    /// keyboard: pressed in order, released in reverse. Throws `IOSDeviceInputFailure` or `TrailError`.
    func sendKeyChord(_ usages: [UInt16]) async throws
    /// Whether VoiceOver reads touches that come from the host (iOS 27 and later). On iOS 26 they go to the app under
    /// VoiceOver, so a point cannot be focused from the host.
    var voiceOverReadsHostTouch: Bool { get }
    /// The screen's viewport in points, the way the interface is turned now (landscape when the UI draws sideways),
    /// without reading the accessibility tree: the interface's grid the last tree read found while the device is held
    /// the same way (iPad Display Zoom), else lockdown's size (cached by the generation) and the cached orientation.
    /// Nil when it cannot be read (logged by the connection); never throws, so a receipt never fails for it.
    func screenViewportInPoints() async -> ScreenRect?
    /// The RSD services the device lists (which tools it can serve at all: a missing instruments hub is a missing
    /// developer disk image).
    var offeredServices: [String] { get }
    /// What tool providers keep for this generation (such as the cached configuration snapshot).
    var attachments: IOSDeviceGenerationAttachments { get }
    /// The device's UDID, for logs.
    var udid: String { get }
}

public extension IOSDeviceStateToolsConnection {
    /// A connection without log access (a test fake) has no logs.
    func logServices() throws -> any IOSDeviceLogServices {
        throw IOSDeviceServiceFailure.unsupported("This physical device connection has no log services.")
    }

    /// A connection without lockdown access (a test fake) has no regional settings.
    func regionalServices() throws -> any IOSDeviceRegionalServices {
        throw IOSDeviceServiceFailure.unsupported("This physical device connection has no regional settings.")
    }

    func sendTouchContacts(_ contacts: [IOSDeviceTouchContact]) async throws {
        throw IOSDeviceInputFailure.unavailable("Multi-touch is not available on this connection.")
    }

    func sendKeyChord(_ usages: [UInt16]) async throws {
        throw IOSDeviceInputFailure.unavailable("Keyboard chords are not available on this connection.")
    }

    var voiceOverReadsHostTouch: Bool { true }

    /// A connection without display access (a test fake) does not know its screen.
    func screenViewportInPoints() async -> ScreenRect? { nil }

    /// A connection without storage gets a fresh one per call: nothing is shared, so nothing is wrongly kept.
    var attachments: IOSDeviceGenerationAttachments { IOSDeviceGenerationAttachments() }

    var udid: String { "unknown" }
}

/// The RSD service names behind each device-state tool.
public enum IOSDeviceServiceName {
    public static let display = "com.apple.coredevice.displayservice"
    public static let instruments = "com.apple.instruments.dtservicehub"
    public static let pasteboard = "com.apple.coredevice.pasteboardservice"
    public static let configuration = "com.apple.coredevice.configuration"
}

// MARK: Restore keys

public extension DeviceRestoreKey {
    /// One ledger key per accessibility setting. `reduceMotion` is `.accessibilityReduceMotion`.
    static func accessibility(_ setting: IOSDeviceConfigurationSetting) -> DeviceRestoreKey {
        switch setting {
        case .reduceMotion: .accessibilityReduceMotion
        default: DeviceRestoreKey(rawValue: "accessibility.\(setting.rawValue)")
        }
    }

    /// The setting a ledger key stands for, when it is one of the accessibility keys.
    var accessibilitySetting: IOSDeviceConfigurationSetting? {
        guard rawValue.hasPrefix("accessibility.") else { return nil }
        return IOSDeviceConfigurationSetting(rawValue: String(rawValue.dropFirst("accessibility.".count)))
    }
}

/// What the ledger keeps for the clipboard: the text the device had, `nil` when it held none (then Trail puts back
/// an empty text, the closest the service allows).
public struct IOSDeviceClipboardRestore: Sendable, Hashable, Codable {
    public let text: String?

    public init(text: String?) {
        self.text = text
    }
}

/// What the ledger keeps for VoiceOver: whether it was on before the first toggle of the Session.
public struct IOSDeviceVoiceOverRestore: Sendable, Hashable, Codable {
    public let enabled: Bool

    public init(enabled: Bool) {
        self.enabled = enabled
    }
}

/// What the ledger keeps for location: the device was not being simulated (its real location).
public struct IOSDeviceLocationRestore: Sendable, Hashable, Codable {
    public let simulated: Bool

    public init(simulated: Bool = false) {
        self.simulated = simulated
    }
}

// MARK: Regional JSON

/// The JSON of `trail_idevice_lockdown_regional_json` / `…_regional_set_json` (ABI 15). A lockdown failure is told
/// as the service failure the tool errors already know: an untrusted or locked device refused, a lost one is
/// unavailable.
private let regionalJSONLogger = TrailLogger(.ios, "device-regional-json")

public enum IOSDeviceRegionalJSON {
    private struct Envelope: Decodable {
        struct Values: Decodable {
            let Language: String?
            let Locale: String?
            let TimeZone: String?
            let SupportedLocales: [String]?
            let SupportedLanguages: [String]?
            let issues: [String]?
        }

        struct Failure: Decodable {
            let kind: String
            let message: String
        }

        let ok: Bool
        let values: Values?
        let error: Failure?
    }

    public static func decodeValues(_ data: Data) throws -> IOSDeviceRegionalValues {
        let envelope = try decode(data)
        guard let values = envelope.values else {
            throw IOSDeviceServiceFailure.unavailable("The regional reply carried no values.")
        }
        // A key the device did not answer is nil above; why is told here, never dropped.
        for issue in values.issues ?? [] {
            regionalJSONLogger.debug("The iPhone did not answer a regional key cause=\(issue, privacy: .private)")
        }
        return IOSDeviceRegionalValues(
            language: values.Language,
            locale: values.Locale,
            timeZone: values.TimeZone,
            supportedLocales: values.SupportedLocales,
            supportedLanguages: values.SupportedLanguages
        )
    }

    public static func decodeAck(_ data: Data) throws {
        _ = try decode(data)
    }

    private static func decode(_ data: Data) throws -> Envelope {
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw IOSDeviceServiceFailure.unavailable("The regional reply was not understood.")
        }
        if envelope.ok { return envelope }
        let message = envelope.error?.message ?? "The regional reply carried no values."
        switch envelope.error?.kind {
        case "untrusted", "locked", "refused": throw IOSDeviceServiceFailure.refused(message)
        default: throw IOSDeviceServiceFailure.unavailable(message)
        }
    }
}
