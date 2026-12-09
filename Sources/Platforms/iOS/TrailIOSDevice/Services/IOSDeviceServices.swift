import Foundation

/// Why a physical-device tool call failed. Mirrors the library's error kinds; the caller maps them to Trail errors.
public enum IOSDeviceServiceFailure: Error, Sendable, Hashable {
    /// The service link failed (nothing, or nothing known, happened on the device). With `tunnel: "alive"` in the
    /// library's answer it is contained to the call; an answer without the field (unknown) also lands here and is
    /// treated as before.
    case unavailable(String)
    /// The generation's tunnel is gone (the library proved it with a `CheckTunnel` round trip after dropping a link,
    /// the Session cannot go on and is retired. A timeout or link failure with the tunnel `alive` stays
    /// `.timeout` / `.unavailable`.
    case tunnelLost(String)
    /// The device answered with an error: the operation did not happen.
    case refused(String)
    /// No answer in time: the outcome is unknown.
    case timeout(String)
    /// Not asked: a recent call to the same device service timed out, so the library fails fast during a backoff
    /// window (15 s doubling to 120 s) instead of piling more requests on a service that stopped answering. Nothing
    /// was sent, so the outcome of a change is known: it did not happen. The message says how long Trail waits.
    case backingOff(String)
    /// The device does not offer the service (an older or restricted iOS).
    case unsupported(String)
    /// Refused locally before anything was sent (invalid arguments).
    case rejected(String)
    case other(String)

    public var message: String {
        switch self {
        case let .unavailable(message), let .tunnelLost(message), let .refused(message), let .timeout(message), let .backingOff(message),
             let .unsupported(message), let .rejected(message), let .other(message):
            message
        }
    }
}

/// An app the device lists (`listapps`).
public struct IOSDeviceInstalledApp: Sendable, Hashable, Decodable {
    public let bundleIdentifier: String
    public let name: String
    public let path: String
    public let version: String?
    public let bundleVersion: String?
    public let isRemovable: Bool
    public let isFirstParty: Bool
    /// Signed with a development profile (a build the developer installed), not an App Store or TestFlight app.
    public let isDeveloperApp: Bool
    public let isInternal: Bool
    public let isHidden: Bool
    public let isAppClip: Bool
    /// The URL schemes the app declares; nil when the reading did not include them.
    public let urlSchemes: [String]?

    public init(
        bundleIdentifier: String,
        name: String,
        path: String,
        version: String? = nil,
        bundleVersion: String? = nil,
        isRemovable: Bool = true,
        isFirstParty: Bool = false,
        isDeveloperApp: Bool = false,
        isInternal: Bool = false,
        isHidden: Bool = false,
        isAppClip: Bool = false,
        urlSchemes: [String]? = nil
    ) {
        self.urlSchemes = urlSchemes
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.path = path
        self.version = version
        self.bundleVersion = bundleVersion
        self.isRemovable = isRemovable
        self.isFirstParty = isFirstParty
        self.isDeveloperApp = isDeveloperApp
        self.isInternal = isInternal
        self.isHidden = isHidden
        self.isAppClip = isAppClip
    }
}

/// The process a launch started.
public struct IOSDeviceLaunchedProcess: Sendable, Hashable, Decodable {
    public let pid: UInt32
    public let processIdentifierVersion: UInt32
    /// The executable's path relative to the app bundle.
    public let executable: String

    public init(pid: UInt32, processIdentifierVersion: UInt32 = 0, executable: String = "") {
        self.pid = pid
        self.processIdentifierVersion = processIdentifierVersion
        self.executable = executable
    }
}

/// One running process (`listprocesses`).
public struct IOSDeviceProcess: Sendable, Hashable, Decodable {
    public let pid: UInt32
    public let executable: String?

    public init(pid: UInt32, executable: String? = nil) {
        self.pid = pid
        self.executable = executable
    }
}

/// One running process with the device's own "in front" flag (instruments `deviceinfo`, `foregroundRunning`).
/// System UI services (the keyboard, the accessibility UI server) report it too: which one is the foreground
/// application is Trail's decision (`IOSDeviceApplicationContextProvider`).
public struct IOSDeviceForegroundProcess: Sendable, Hashable, Decodable {
    public let pid: UInt32
    /// The executable's name.
    public let name: String
    /// The device's path of the executable (inside the app bundle for an application).
    public let realAppName: String
    public let isApplication: Bool
    /// `nil` when the device omits the flag.
    public let foregroundRunning: Bool?

    public init(
        pid: UInt32,
        name: String = "",
        realAppName: String = "",
        isApplication: Bool = true,
        foregroundRunning: Bool? = nil
    ) {
        self.pid = pid
        self.name = name
        self.realAppName = realAppName
        self.isApplication = isApplication
        self.foregroundRunning = foregroundRunning
    }
}

/// How a process the Trail watched ended (`monitorprocesstermination`). The device sends the status once, when the
/// process is gone; a field it did not send is `nil`.
public struct IOSDeviceProcessTermination: Decodable, Sendable, Hashable {
    public let pid: UInt32
    /// The signal that ended the process (9 = killed, 11 = segmentation fault, ...).
    public let terminatingSignal: Int32?
    public let wasCoreDumpCreated: Bool?
    public let exitCode: Int32?

    public init(
        pid: UInt32,
        terminatingSignal: Int32? = nil,
        wasCoreDumpCreated: Bool? = nil,
        exitCode: Int32? = nil
    ) {
        self.pid = pid
        self.terminatingSignal = terminatingSignal
        self.wasCoreDumpCreated = wasCoreDumpCreated
        self.exitCode = exitCode
    }
}

/// One Darwin notification the device relayed (`notification_proxy`).
public struct IOSDeviceNotification: Decodable, Sendable, Hashable {
    public let name: String

    public init(name: String) {
        self.name = name
    }
}

/// The signals Trail sends to a process. Which process may be signalled is the caller's policy.
public enum IOSDeviceSignal: UInt32, Sendable, Hashable {
    case terminate = 15
    case kill = 9
}

/// What the device confirmed after a signal.
public struct IOSDeviceSignalDelivery: Sendable, Hashable, Decodable {
    public let pid: UInt32
    public let signal: UInt32

    public init(pid: UInt32, signal: UInt32) {
        self.pid = pid
        self.signal = signal
    }
}

/// An app icon as the device rendered it.
public struct IOSDeviceAppIcon: Sendable, Hashable {
    public let png: Data
    public let pixelWidth: Double
    public let pixelHeight: Double
    /// The device had no real icon and drew a generic one.
    public let isPlaceholder: Bool

    public init(png: Data, pixelWidth: Double, pixelHeight: Double, isPlaceholder: Bool) {
        self.png = png
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.isPlaceholder = isPlaceholder
    }
}

/// A file domain of the device's file service. Paths are relative to the domain root.
public enum IOSDeviceFileDomain: Sendable, Hashable {
    /// An app's own data container (apps signed for development; the App Store ones refuse).
    case appDataContainer(bundleIdentifier: String)
    case appGroupDataContainer(groupIdentifier: String)
    case temporary
    /// The system crash-log store.
    case systemCrashLogs

    /// The library's name of the domain.
    public var wireName: String {
        switch self {
        case .appDataContainer: "appDataContainer"
        case .appGroupDataContainer: "appGroupDataContainer"
        case .temporary: "temporary"
        case .systemCrashLogs: "systemCrashLogs"
        }
    }

    /// The bundle or group identifier the container domains need; empty for the others.
    public var identifier: String {
        switch self {
        case let .appDataContainer(bundleIdentifier): bundleIdentifier
        case let .appGroupDataContainer(groupIdentifier): groupIdentifier
        case .temporary, .systemCrashLogs: ""
        }
    }
}

/// The typed device tools of a physical iPhone (design A): one method per operation, each over its vendor
/// wrapper in the Rust library. The FFI sits behind this protocol so the providers are tested with a fake.
/// Every method throws `IOSDeviceServiceFailure`.
public protocol IOSDeviceServices: Sendable {
    /// User and system apps; App Clips and internal builds are not listed.
    func installedApps(includeHidden: Bool) async throws -> [IOSDeviceInstalledApp]
    func launchApp(
        bundleIdentifier: String,
        arguments: [String],
        environment: [String: String],
        terminateExisting: Bool
    ) async throws -> IOSDeviceLaunchedProcess
    func runningProcesses() async throws -> [IOSDeviceProcess]
    /// The running processes with the device's foreground flag (needs the developer disk image: `.unsupported`
    /// without it). One call is ~600 processes in ~0.7 s.
    func foregroundProcesses() async throws -> [IOSDeviceForegroundProcess]
    func signalProcess(pid: UInt32, signal: IOSDeviceSignal) async throws -> IOSDeviceSignalDelivery
    /// The device answers neither success nor failure: confirm by listing the apps.
    func uninstallApp(bundleIdentifier: String) async throws
    /// Installs the already signed `.ipa` file or `.app` folder at `url` (upload, then install). The device's own
    /// refusal (signature, profile, device not listed) is `.refused` with its text.
    func installApp(at url: URL) async throws
    /// One installed app's details (schemes, entitlements, sizes); an app that is not installed is `.refused`.
    func appDetails(bundleIdentifier: String) async throws -> IOSDeviceAppDetails
    /// The icon rendered at `side` x `side` points (1...1024).
    func appIcon(bundleIdentifier: String, side: Int) async throws -> IOSDeviceAppIcon
    func listFiles(domain: IOSDeviceFileDomain, path: String) async throws -> [String]
    /// Copies one file to `destination` on the Mac; returns its size in bytes. The whole file is read into
    /// memory by the library first.
    func pullFile(domain: IOSDeviceFileDomain, path: String, to destination: URL) async throws -> Int
    /// Watches one process until it ends: `events` receives one `.element` (an `IOSDeviceProcessTermination` as JSON)
    /// when it does, then `.ended`. One service connection per channel and no call timeout; `close()` before the
    /// termination delivers nothing. Same rules as every channel: `events` must not block.
    func openTerminationMonitor(
        pid: UInt32,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel
    /// Observes Darwin notifications by name (1...32 names; for example
    /// `com.apple.mobile.application_installed`): `events` receives one `.element` (an `IOSDeviceNotification` as
    /// JSON) per relay. An empty or invalid list is `.rejected`.
    func openNotifications(
        _ names: [String],
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel
    /// Watches the device's language, region and time zone: `events` receives one `.element` (`{"name":"language|
    /// region|timeZone"}`) per change, whoever made it (the Settings app, a shell, Trail). Built from the device's
    /// syslog, filtered in the library. Same channel rules as `openNotifications`.
    func openRegionalWatch(
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel
}

extension IOSDeviceServices {
    /// Conformers that predate the foreground flag (test fakes) do not offer it.
    public func foregroundProcesses() async throws -> [IOSDeviceForegroundProcess] {
        throw IOSDeviceServiceFailure.unsupported("This device connection does not report the foreground process.")
    }

    /// Conformers that predate the channels (test fakes of apps and processes only) do not offer them.
    public func openTerminationMonitor(
        pid: UInt32,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        throw IOSDeviceServiceFailure.unsupported("This device connection does not watch process termination.")
    }

    public func openNotifications(
        _ names: [String],
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        throw IOSDeviceServiceFailure.unsupported("This device connection does not observe notifications.")
    }

    public func openRegionalWatch(
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        throw IOSDeviceServiceFailure.unsupported("This device connection does not watch regional changes.")
    }
}

/// What an open channel pushes, on the generation's own thread, without being asked.
public enum IOSDeviceChannelEvent: Sendable, Hashable {
    /// One element the device pushed, as JSON (data as base64, dates as text).
    case element(Data)
    /// The stream finished (`nil`) or failed. Always the last event of a channel that was not closed first.
    case ended(IOSDeviceServiceFailure?)
    /// An event this version cannot read; for the debug log.
    case issue(String)
}

/// An open event channel of a generation. `close()` ends it: no event is delivered after it returns.
public protocol IOSDeviceChannel: Sendable {
    func close() async throws
}

/// The generic CoreDevice primitives (design A): for the formats Trail discovers and encodes itself
/// (`openURL`, the process-termination monitor, VoiceOver). Used only by the encoders in
/// `TrailIOSDevice/CoreDevice/`; operations with a typed method above never go through here.
public protocol IOSCoreDeviceInvoking: Sendable {
    /// One invocation on RSD service `service`. `feature` and/or `action` (at least one): both = a feature with an
    /// action identifier, only `feature` = a feature, only `action` = an action without a feature (the
    /// configuration service). `input` and the answer are plists (XML or binary); dates, UIDs and integers beyond
    /// Int64 are refused. Throws `IOSDeviceServiceFailure`.
    func invoke(service: String, feature: String?, action: String?, input: Data) async throws -> Data

    /// Opens a streaming invocation; `events` is called from the generation's thread until the channel's
    /// `close()` returns, and must not block. Throws `IOSDeviceServiceFailure`.
    func openChannel(
        service: String,
        feature: String,
        input: Data,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel
}
