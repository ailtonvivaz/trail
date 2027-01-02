import Foundation
import Observation
import TrailLogging

/// What a device kind (platform + physical or virtual) never offers, derived from what the Tool
/// providers implement (ios-simulator-tools, ios-device-tools, android-emulator-tools,
/// android-device-tools). A device never changes kind, so this is known the moment the device is
/// shown; the daemon's tool capability report only refines it (a missing developer disk image, an
/// older OS).
enum DeviceToolKind: Hashable, Sendable {
    case iOSSimulator
    case iOSDevice
    case androidEmulator
    case androidDevice

    init(platform: DesktopDevicePlatform, isPhysical: Bool) {
        switch (platform, isPhysical) {
        case (.iOS, false): self = .iOSSimulator
        case (.iOS, true): self = .iOSDevice
        case (.android, false): self = .androidEmulator
        case (.android, true): self = .androidDevice
        }
    }

    /// Capability ids the kind's provider has no channel for. iOS device: permissions, biometrics and
    /// camera report `physical_unsupported`; network and app data are not listed at all. Android
    /// device: no camera, but a debugger can inspect an app's network. The microphone is simulated
    /// on the iOS Simulator and the Android Emulator.
    var unsupportedCapabilities: Set<String> {
        switch self {
        case .iOSSimulator: []
        case .androidEmulator: []
        case .iOSDevice: ["permissions", "biometrics", "camera", "network", "appData", "microphone"]
        case .androidDevice: ["camera", "microphone"]
        }
    }
}

/// Which of the device's capabilities its provider says it has no channel for (`physical_unsupported`),
/// read from the daemon's tool capability report. Those tools and sections are hidden, not shown with an
/// error; a capability that is unavailable for a fixable reason (`ddi_missing`, `os_version_unsupported`)
/// stays visible with its reason. Nothing is hidden until the report arrives.
@MainActor
@Observable
final class ToolAvailabilityController {
    /// Capability ids (`permissions`, `camera`, ...) the device has no channel for.
    private(set) var unsupportedCapabilities: Set<String> = []
    /// Every capability the report lists, with its operation ids; nil until the report arrives.
    private(set) var reportedOperations: [String: Set<String>]?
    /// The operations the report lists as ready, per capability; nil until the report arrives.
    private(set) var readyOperations: [String: Set<String>]?
    /// Runs when a report arrives (and once on `observeReports`), for a controller that follows an operation.
    @ObservationIgnored private var reportObserver: (@MainActor (ToolAvailabilityController) -> Void)?

    private static let unsupportedCode = "physical_unsupported"

    /// The last report per device id, kept in memory: switching back to a device is instant.
    private struct Report {
        var unsupported: Set<String>
        var operations: [String: Set<String>]
        var ready: [String: Set<String>]
    }
    private static var lastReports: [String: Report] = [:]

    /// Test hook: forget every remembered report.
    static func resetCache() { lastReports = [:] }

    private let deviceID: String
    private let kindUnsupported: Set<String>
    /// On a physical device a capability the provider does not list at all (network, app data, the
    /// accessibility tree until it is supported) has no channel either, so its tool is hidden too.
    private let isPhysical: Bool
    private let isInstance: Bool
    var instanceOperations: Set<String>
    private let service: any DesktopRuntimeOperabilityServicing
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    init(
        deviceID: String,
        isPhysical: Bool = false,
        kind: DeviceToolKind? = nil,
        isInstance: Bool = false,
        instanceOperations: Set<String> = [],
        service: any DesktopRuntimeOperabilityServicing
    ) {
        self.deviceID = deviceID
        self.isPhysical = isPhysical
        self.isInstance = isInstance
        self.instanceOperations = instanceOperations
        self.service = service
        kindUnsupported = kind?.unsupportedCapabilities ?? []
        let cached = Self.lastReports[deviceID]
        unsupportedCapabilities = kindUnsupported.union(cached?.unsupported ?? [])
        reportedOperations = cached?.operations
        readyOperations = cached?.ready
    }

    /// Whether the report lists `operation` of `capabilityID` as ready; nil until the report arrives.
    func isReady(_ capabilityID: String, operation: String) -> Bool? {
        guard let readyOperations else { return nil }
        return readyOperations[capabilityID]?.contains(operation) == true
    }

    /// Calls `observer` now (with what is known) and after every report.
    func observeReports(_ observer: @escaping @MainActor (ToolAvailabilityController) -> Void) {
        reportObserver = observer
        observer(self)
    }

    func isUnsupported(_ capabilityID: String) -> Bool {
        unsupportedCapabilities.contains(capabilityID) || (isInstance && reportedOperations?[capabilityID] == nil)
    }

    /// Whether a tool is hidden: it needs capabilities and every one of them is unsupported.
    func hides(_ tool: InspectorTool) -> Bool {
        if isInstance {
            // The app itself is the target. Notifications, system-wide app management and crash
            // reports need separate channels. All toolbox tabs use the normal report.
            switch tool {
            case .applications, .push: return true
            case .crashes: return !instanceOperations.contains("list_crashes")
            case .deepLinks: return !instanceOperations.contains("open_url")
            case .info: return false
            // The usual panels, or none: their switch needs an engine that takes a source and gives it back.
            case .camera: return reportedOperations?["camera"]?.contains("clear") != true
            case .microphone: return reportedOperations?["microphone"]?.contains("set") != true
            default: break
            }
        }
        let needed = isInstance && tool == .permissions ? ["permissions", "biometrics"] : tool.capabilityIDs
        guard !needed.isEmpty else { return false }
        if needed.allSatisfy({ isUnsupported($0) }) { return true }
        guard isPhysical || isInstance, let reported = reportedOperations else { return false }
        if needed.allSatisfy({ reported[$0] == nil }) { return true }
        if let operation = tool.requiredOperation {
            return !needed.contains { reported[$0]?.contains(operation) == true }
        }
        return false
    }

    /// Whether the device may be read now. A physical one the person stopped using is not: the
    /// last report stands until it is used again.
    @ObservationIgnored var allowsRefresh: @MainActor () -> Bool = { true }

    /// A report was asked for since the last `stop` or refusal.
    var isRefreshing: Bool { refreshTask != nil }

    func refresh() {
        refreshTask?.cancel()
        refreshTask = nil
        guard allowsRefresh() else { return }
        refreshTask = Task { [weak self, deviceID, service] in
            do {
                let capabilities = try await service.runtimeToolCapabilities(deviceID: deviceID)
                try Task.checkCancellation()
                guard let self else { return }
                let operations = Dictionary(
                    capabilities.map { ($0.capabilityID, Set($0.operations.map(\.operationID))) },
                    uniquingKeysWith: { $0.union($1) }
                )
                let ready = Dictionary(
                    capabilities.map {
                        ($0.capabilityID, Set($0.operations.filter { $0.status == .ready }.map(\.operationID)))
                    },
                    uniquingKeysWith: { $0.union($1) }
                )
                let unsupported = Set(
                    capabilities
                        .filter { $0.status == .unavailable && $0.diagnosticCode == Self.unsupportedCode }
                        .map(\.capabilityID)
                )
                reportedOperations = operations
                readyOperations = ready
                unsupportedCapabilities = kindUnsupported.union(unsupported)
                // A discarded instance ID is never reused.
                if !isInstance {
                    Self.lastReports[deviceID] = Report(unsupported: unsupported, operations: operations, ready: ready)
                }
                reportObserver?(self)
            } catch is CancellationError {
                return
            } catch {
                // Best effort: without the report every tool stays visible and says its own reason.
                DesktopLog.runtime.debug(
                    "Tool capability report unavailable device=\(deviceID, privacy: .id) code=\(error: error)"
                )
            }
        }
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
    }
}
