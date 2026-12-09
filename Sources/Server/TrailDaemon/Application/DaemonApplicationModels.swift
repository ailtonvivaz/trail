import Foundation
import TrailRuntime
import TrailTools

enum DaemonApplicationOperation: Sendable {
    case select(String)
    case install(URL)
    case uninstall(String)
    case launch(String?, ApplicationLaunchOptions)
    case activate(String?)
    case terminate(String?)
    case reset(String?)
    case clearData(String?)
    case openURL(URL)
}

enum DaemonLifecyclePhase: String, Sendable, Hashable {
    case accepting
    case draining
    case stopped
}

enum DaemonAdapterStatus: String, Sendable, Hashable {
    case ready
    case degraded
    case unavailable
    /// Host toolchain absent; optional platform, never degradation.
    case notConfigured
}

struct DaemonAdapterDescriptor: Sendable, Hashable {
    let adapterID: String
    let namespace: DeviceNamespace
    let status: DaemonAdapterStatus
    let diagnostic: SafeDiagnostic?

    init(
        adapterID: String,
        namespace: DeviceNamespace,
        status: DaemonAdapterStatus,
        diagnostic: SafeDiagnostic? = nil
    ) throws {
        guard !adapterID.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Daemon adapter ID must not be empty."
            )
        }
        self.adapterID = adapterID
        self.namespace = namespace
        self.status = status
        self.diagnostic = diagnostic
    }

    private init(copying source: Self, status: DaemonAdapterStatus, diagnostic: SafeDiagnostic?) {
        adapterID = source.adapterID
        namespace = source.namespace
        self.status = status
        self.diagnostic = diagnostic
    }

    func projecting(status: DaemonAdapterStatus, diagnostic: SafeDiagnostic?) -> Self {
        Self(copying: self, status: status, diagnostic: diagnostic)
    }
}

struct DaemonHealthSnapshot: Sendable, Hashable {
    let daemonBootID: String
    let lifecyclePhase: DaemonLifecyclePhase
    let adapters: [DaemonAdapterDescriptor]

    var isReady: Bool { lifecyclePhase == .accepting }
}

struct DaemonSessionProbeResult: Sendable, Hashable {
    /// Snapshot captured after the functional ping and while the finite owner still held its lease.
    let session: SessionSnapshot
    let ping: SessionPingReceipt
    let released: Bool
    /// The device's lock as the Session knows it; nil when the platform reports none.
    let deviceLock: DeviceLockState?
}

struct DaemonDeviceStartResult: Sendable, Hashable {
    let device: DeviceDescriptor
    let reference: String
    let alreadyStarted: Bool
}

struct DaemonDeviceStopResult: Sendable, Hashable {
    let device: DeviceDescriptor
    let reference: String
    let alreadyStopped: Bool
}

struct DaemonDeviceRestartResult: Sendable, Hashable {
    let device: DeviceDescriptor
    let reference: String
    let wasStopped: Bool
}

struct DaemonApplicationContextResult: Sendable, Hashable {
    let deviceID: DeviceID
    let sessionID: String
    let sessionGeneration: UInt64
    let snapshot: ApplicationContextSnapshot
}

struct DaemonApplicationIconResult: Sendable, Hashable {
    let deviceID: DeviceID
    let sessionID: String
    let generation: UInt64
    let icon: TrailRuntime.ApplicationIcon
}

struct DaemonHostCameraCatalogResult: Sendable, Hashable {
    let deviceID: DeviceID
    let sessionID: String
    let generation: UInt64
    let catalog: HostCameraCatalog
}

enum SessionHoldReleaseReason: String, Sendable, Hashable {
    case clientRequest
    case disconnected
    case cancelled
    case daemonShutdown
    case invalidated
}

struct SessionHoldRelease: Sendable, Hashable {
    let connectionID: String
    let deviceID: DeviceID
    let sessionID: String
    let reason: SessionHoldReleaseReason
}

struct ScreenStreamRelease: Sendable, Hashable {
    let connectionID: String
    let streamID: String
    let deviceID: DeviceID
    let sessionID: String
    let generation: UInt64
    let reason: SessionHoldReleaseReason
}

struct DaemonShutdownResult: Sendable, Hashable {
    let daemonBootID: String
    let runtimeReport: RuntimeShutdownReport
}
