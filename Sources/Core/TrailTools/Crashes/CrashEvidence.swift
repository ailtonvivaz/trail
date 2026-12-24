import Foundation
import TrailRuntime

/// The host saw a process of the device end (iOS kqueue `NOTE_EXIT`, Android `has died`).
public struct CrashProcessExit: Hashable, Sendable {
    public let pid: Int32
    public let applicationID: String?
    public let processName: String
    public let at: Date
    public let source: CrashSource
    /// The signal that ended the process when the platform said so (iOS `monitorprocesstermination`); nil when it
    /// did not (a process list diff, Android).
    public let terminatingSignal: Int32?
    /// Whether the platform said a core dump was created for it; nil when it did not say.
    public let coreDumpCreated: Bool?

    /// Signals that mean the process crashed: SIGILL, SIGTRAP, SIGABRT, SIGFPE, SIGBUS, SIGSEGV, SIGSYS (Darwin numbers).
    public static let fatalSignals: Set<Int32> = [4, 5, 6, 8, 10, 11, 12]

    /// The platform's own word that the process crashed: a fatal signal or a core dump. `SIGKILL`/`SIGTERM` and a
    /// plain exit are not (they are a crash only with a system report). False when the platform said nothing.
    public static func isFatal(terminatingSignal: Int32?, coreDumpCreated: Bool?) -> Bool {
        if coreDumpCreated == true { return true }
        return terminatingSignal.map(fatalSignals.contains) ?? false
    }

    public var isFatal: Bool { Self.isFatal(terminatingSignal: terminatingSignal, coreDumpCreated: coreDumpCreated) }

    public init(
        pid: Int32,
        applicationID: String?,
        processName: String,
        at: Date,
        source: CrashSource,
        terminatingSignal: Int32? = nil,
        coreDumpCreated: Bool? = nil
    ) {
        self.terminatingSignal = terminatingSignal
        self.coreDumpCreated = coreDumpCreated
        self.pid = pid
        self.applicationID = applicationID.nonEmpty
        self.processName = processName
        self.at = at
        self.source = source
    }
}

/// A process of the device started (iOS: a new user-app process under `launchd_sim`; Android:
/// ActivityManager's `Start proc`). Not crash evidence: it tells the traild an app that died is
/// running again, so it stops answering for it with that crash.
public struct CrashProcessStart: Hashable, Sendable {
    public let pid: Int32
    public let applicationID: String?
    public let processName: String
    public let at: Date

    public init(pid: Int32, applicationID: String?, processName: String, at: Date) {
        self.pid = pid
        self.applicationID = applicationID.nonEmpty
        self.processName = processName
        self.at = at
    }
}

/// A process's own log said it is going down, and how. Arrives before or right after the
/// death; never decides a crash by itself.
public struct CrashLogSignal: Hashable, Sendable {
    public let pid: Int32?
    public let applicationID: String?
    public let processName: String?
    public let at: Date
    public let kind: CrashKind
    public let message: String?
    public let exception: CrashException?
    /// A stack the log carried (Android `FATAL EXCEPTION`, debuggerd backtrace).
    public let frames: [CrashFrame]?
    public let threadName: String?
    public let javascriptFrames: [JavaScriptStackFrame]?
    /// The line itself proves the process is ending (Android's uncaught-exception handler): a
    /// crash even while the death is held back, as the "keeps stopping" dialog does.
    public let isFatal: Bool
    public let source: CrashSource

    public init(
        pid: Int32?,
        applicationID: String? = nil,
        processName: String? = nil,
        at: Date,
        kind: CrashKind,
        message: String? = nil,
        exception: CrashException? = nil,
        frames: [CrashFrame]? = nil,
        threadName: String? = nil,
        javascriptFrames: [JavaScriptStackFrame]? = nil,
        isFatal: Bool = false,
        source: CrashSource
    ) {
        self.pid = pid
        self.applicationID = applicationID.nonEmpty
        self.processName = processName.nonEmpty
        self.at = at
        self.kind = kind
        self.message = message.nonEmpty
        self.exception = exception
        self.frames = frames.flatMap { $0.isEmpty ? nil : $0 }
        self.threadName = threadName.nonEmpty
        self.javascriptFrames = javascriptFrames.flatMap { $0.isEmpty ? nil : $0 }
        self.isFatal = isFatal
        self.source = source
    }
}

/// Raw bytes of a system report to keep with the crash.
public enum CrashAttachment: Hashable, Sendable {
    /// A file the system wrote (iOS `.ips`); the collection copies it.
    case file(URL)
    /// Text read from a command (Android dropbox); the collection writes it under `name`.
    case contents(name: String, data: Data)
}

/// What a platform report parser read from one system crash report.
public struct CrashSystemReport: Hashable, Sendable {
    public let systemReportID: String
    public let pid: Int32?
    public let processName: String
    public let applicationID: String?
    public let processRole: CrashProcessRole
    public let occurredAt: Date
    public let kind: CrashKind
    public let exception: CrashException?
    /// Only when the report carries the process's own words (Android dropbox body, ANR subject).
    public let message: String?
    public let crashedThread: CrashThread?
    public let exceptionFrames: [CrashFrame]?
    public let application: CrashApplicationInfo?
    public let osVersion: String?
    public let source: CrashSource
    public let attachment: CrashAttachment?

    public init(
        systemReportID: String,
        pid: Int32?,
        processName: String,
        applicationID: String?,
        processRole: CrashProcessRole,
        occurredAt: Date,
        kind: CrashKind,
        exception: CrashException? = nil,
        message: String? = nil,
        crashedThread: CrashThread? = nil,
        exceptionFrames: [CrashFrame]? = nil,
        application: CrashApplicationInfo? = nil,
        osVersion: String? = nil,
        source: CrashSource,
        attachment: CrashAttachment? = nil
    ) {
        self.systemReportID = systemReportID
        self.pid = pid
        self.processName = processName
        self.applicationID = applicationID.nonEmpty
        self.processRole = processRole
        self.occurredAt = occurredAt
        self.kind = kind
        self.exception = exception
        self.message = message.nonEmpty
        self.crashedThread = crashedThread
        self.exceptionFrames = exceptionFrames.flatMap { $0.isEmpty ? nil : $0 }
        self.application = application
        self.osVersion = osVersion.nonEmpty
        self.source = source
        self.attachment = attachment
    }
}

public enum CrashEvidence: Hashable, Sendable {
    case processStarted(CrashProcessStart)
    /// A watched process just ended, before the platform confirmed it as an app's exit (the iOS
    /// watcher waits to tell it from the whole Simulator stopping). Never a crash by itself: it
    /// only tells an action in flight that its app may have died, so it waits for the evidence.
    case processEnded(CrashProcessExit)
    case processExited(CrashProcessExit)
    case logSignal(CrashLogSignal)
    case systemReport(CrashSystemReport, discovery: CrashDiscovery)
}

/// One device's crash evidence as it happens. Closing is idempotent.
public final class CrashEvidenceSubscription: Sendable {
    public let events: AsyncThrowingStream<CrashEvidence, any Error>
    private let closeOperation: @Sendable () async -> Void

    public init(
        events: AsyncThrowingStream<CrashEvidence, any Error>,
        close: @escaping @Sendable () async -> Void
    ) {
        self.events = events
        closeOperation = close
    }

    public func close() async {
        await closeOperation()
    }
}

/// Which device to watch. Watching only reads (process table, system reports, logs): it controls
/// nothing on the device.
public struct CrashWatchTarget: Hashable, Sendable {
    public let deviceID: DeviceID
    /// Installed apps with their bundle path, so a process can be named by its app.
    public let applications: [InstalledApplication]
    /// The passive access to the device's Session generation, for a provider whose evidence
    /// only exists behind the device's own channel (a physical iPhone's process list and crash
    /// reports travel its tunnel). It holds no lease and is valid for one generation. Simulator and
    /// emulator providers ignore it. Not part of the target's identity.
    public let session: PassiveSessionAccess?

    public init(
        deviceID: DeviceID,
        applications: [InstalledApplication] = [],
        session: PassiveSessionAccess? = nil
    ) {
        self.deviceID = deviceID
        self.applications = applications
        self.session = session
    }

    public static func == (lhs: CrashWatchTarget, rhs: CrashWatchTarget) -> Bool {
        lhs.deviceID == rhs.deviceID && lhs.applications == rhs.applications
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(deviceID)
        hasher.combine(applications)
    }
}

/// A platform's crash evidence: live (`watch`) and from its stored reports (`history`).
public protocol CrashEvidenceProvider: Sendable {
    var namespace: DeviceNamespace { get }

    func watch(_ target: CrashWatchTarget) async throws -> CrashEvidenceSubscription

    /// Every system report of this device the platform still keeps, oldest first.
    func history(_ target: CrashWatchTarget) async throws -> [CrashSystemReport]

    /// Whether the evidence is read only while a Session generation lives: a physical device,
    /// which Trail touches only while someone uses it through Trail. The monitor then follows the device's Session generations instead of watching on its own: it
    /// opens `watch`/`history` with `CrashWatchTarget.session` on each `.ready`, closes on
    /// `.ending`, and never opens, keeps or extends a Session.
    var requiresSession: Bool { get }

    /// The device's installed apps, read through `target.session`, for a provider that requires a
    /// Session (the monitor must not open one to ask). Providers that do not return `[]`: the
    /// monitor's own lookup serves them.
    func installedApplications(_ target: CrashWatchTarget) async throws -> [InstalledApplication]
}

extension CrashEvidenceProvider {
    public var requiresSession: Bool { false }

    public func installedApplications(_ target: CrashWatchTarget) async throws -> [InstalledApplication] { [] }
}
