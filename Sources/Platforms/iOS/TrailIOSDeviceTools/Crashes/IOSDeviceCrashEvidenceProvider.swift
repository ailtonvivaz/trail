import Foundation
import TrailIOSDevice
import TrailLogging
import TrailRuntime
import TrailTools

/// The crash evidence of a physical iPhone. Everything travels the Session's tunnel, so the watch needs a
/// Session generation and gets it as a passive access (`CrashWatchTarget.session`): no lease, valid for
/// one generation, opened by the monitor on the Runtime's `.ready` and closed on `.ending`. Without one it answers
/// `device_not_ready`. What died while no Session was open enters through `history` on the next generation.
extension IOSDeviceToolsProvider: CrashEvidenceProvider {
    public var requiresSession: Bool { true }

    public func installedApplications(_ target: CrashWatchTarget) async throws -> [InstalledApplication] {
        let services = try await borrowedServices(target)
        let apps: [IOSDeviceInstalledApp]
        do {
            apps = try await services.installedApps(includeHidden: false)
        } catch let failure as IOSDeviceServiceFailure {
            throw IOSDeviceLogsErrors.trailError(failure, operation: "crash watch applications", deviceID: target.deviceID)
        }
        return try IOSDeviceCrashWatcher.mapInstalledApplications(apps)
    }

    public func watch(_ target: CrashWatchTarget) async throws -> CrashEvidenceSubscription {
        let tools = try await borrowedTools(target)
        let (events, continuation) = AsyncThrowingStream<CrashEvidence, any Error>
            .makeStream(bufferingPolicy: .bufferingOldest(256))
        let watcher = IOSDeviceCrashWatcher(
            udid: target.deviceID.nativeIdentifier,
            services: tools.services,
            expectedExits: tools.exits,
            applications: target.applications,
            configuration: crashes,
            continuation: continuation,
            processStarts: tools.processStarts,
            applicationChanges: tools.applicationChanges,
            selectionChanges: tools.selectionChanges,
            refreshCues: tools.lockChanges,
            inventoryChanges: tools.inventoryChanges,
            selectedApplication: tools.selectedApplication,
            now: now
        )
        do {
            try await watcher.start()
        } catch {
            await watcher.stop()
            throw error
        }
        continuation.onTermination = { @Sendable _ in Task { await watcher.stop() } }
        return CrashEvidenceSubscription(events: events, close: { await watcher.stop() })
    }

    public func history(_ target: CrashWatchTarget) async throws -> [CrashSystemReport] {
        let services = try await borrowedServices(target)
        return try await IOSDeviceCrashWatcher.readHistory(
            udid: target.deviceID.nativeIdentifier,
            services: services,
            applications: target.applications,
            configuration: crashes
        )
    }

    /// Only the device tools, for a one-off reading: no signal channel is opened for it.
    private func borrowedServices(_ target: CrashWatchTarget) async throws -> any IOSDeviceServices {
        let (session, deviceID) = try sessionAccess(target)
        return try await IOSDeviceToolCall.run(
            session,
            as: (any IOSDeviceCrashConnection).self,
            map: { IOSDeviceLogsErrors.map($0, operation: "crash watch", deviceID: deviceID) }
        ) { connection in
            try connection.deviceServices()
        }
    }

    /// The device tools, the exits Trail asked for and the process-start cues of the Session's generation, borrowed
    /// once; the watcher keeps them, not the connection.
    private func borrowedTools(
        _ target: CrashWatchTarget
    ) async throws -> BorrowedTools {
        let (session, deviceID) = try sessionAccess(target)
        return try await IOSDeviceToolCall.run(
            session,
            as: (any IOSDeviceCrashConnection).self,
            map: { IOSDeviceLogsErrors.map($0, operation: "crash watch", deviceID: deviceID) }
        ) { connection in
            try await Self.borrowTools(from: connection, deviceID: deviceID)
        }
    }

    private func sessionAccess(_ target: CrashWatchTarget) throws -> (PassiveSessionAccess, DeviceID) {
        guard target.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The physical iOS device crash watcher cannot serve this device namespace.",
                details: [.init(key: "deviceId", value: target.deviceID.rawValue)]
            )
        }
        guard let session = target.session else {
            throw TrailError(
                code: .deviceNotReady,
                message: "Crash evidence of a physical iPhone needs a Session generation.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: target.deviceID.rawValue),
                    .init(key: "reason", value: "session_required"),
                ]
            )
        }
        return (session, target.deviceID)
    }

    static func borrowTools(
        from connection: any IOSDeviceCrashConnection,
        deviceID: DeviceID
    ) async throws -> BorrowedTools {
        let services = try connection.deviceServices()
        let lockChanges = try await connection.deviceLockChanges()
        let inventoryChanges: AsyncStream<Void>?
        do {
            inventoryChanges = try await connection.applicationInventoryChanges()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            IOSDeviceToolsLog.crashes.debug(
                "application inventory signal unavailable for crash watch",
                ["device": .id(deviceID.nativeIdentifier), "error.type": .type(of: error), "error": .error(error)]
            )
            inventoryChanges = nil
        }
        return BorrowedTools(
            services: services,
            exits: connection.expectedExits,
            processStarts: connection.processStarts.subscribe(),
            applicationChanges: connection.applicationProcessChanges(),
            selectionChanges: connection.selectedApplicationChanges(),
            lockChanges: lockChanges,
            inventoryChanges: inventoryChanges,
            selectedApplication: { await connection.selectedApplicationID() }
        )
    }
}

/// What the watcher takes from the Session's generation, borrowed once; it keeps these, not the connection.
struct BorrowedTools: Sendable {
    let services: any IOSDeviceServices
    let exits: IOSDeviceExpectedExits
    /// Trail's launches, activations and URLs, with the launched pid when there is one.
    let processStarts: AsyncStream<IOSDeviceProcessStart>
    /// Signals when the foreground reading sees the application processes change.
    let applicationChanges: AsyncStream<Void>
    /// Signals when the Session's selected application changes.
    let selectionChanges: AsyncStream<Void>
    /// Signals on every lock or unlock of the device.
    let lockChanges: AsyncStream<Void>
    /// Signals on every install, update, or removal of an app; nil when the device does not push inventory changes.
    let inventoryChanges: AsyncStream<Void>?
    /// The Session's selected application (the app under test), read locally.
    let selectedApplication: @Sendable () async -> String?
}
