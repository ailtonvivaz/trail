import Foundation
import Synchronization
import TrailIOSDevice

/// A scripted device for the log provider's tests: apps, processes, the log channel and the archive.
final class FakeIOSDeviceLogs: IOSDeviceServices, IOSCoreDeviceInvoking, IOSDeviceLogServices, IOSDeviceLogsConnection, Sendable {
    final class Channel: IOSDeviceChannel, Sendable {
        private let closes = Mutex(0)
        var closeCount: Int { closes.withLock { $0 } }
        func close() async throws { closes.withLock { $0 += 1 } }
    }

    struct Script: Sendable {
        var apps: [IOSDeviceInstalledApp] = []
        var processes: [IOSDeviceProcess] = []
        var archiveBytes = 1_024
        var selectedApplicationID: String?
        var failure: IOSDeviceServiceFailure?
        /// Answers the generic CoreDevice invoke (`action` is the full action identifier); `nil` = unsupported.
        var invoke: (@Sendable (_ action: String, _ input: Data) throws -> Data)?
    }

    struct Calls: Sendable {
        var streamPIDs: [UInt32?] = []
        var archives: [(since: Date, sizeLimit: UInt64, destination: URL)] = []
    }

    private struct State: Sendable {
        var script = Script()
        var calls = Calls()
        var handlers: [@Sendable (IOSDeviceChannelEvent) -> Void] = []
        var channels: [Channel] = []
    }

    private let state = Mutex(State())

    init(_ script: Script = Script()) {
        state.withLock { $0.script = script }
    }

    var calls: Calls { state.withLock { $0.calls } }
    var channels: [Channel] { state.withLock { $0.channels } }

    func invoke(service: String, feature: String?, action: String?, input: Data) async throws -> Data {
        guard let invoke = state.withLock({ $0.script.invoke }), let action else {
            throw IOSDeviceServiceFailure.unsupported("The fake has no generic invoke.")
        }
        return try invoke(action, input)
    }

    func openChannel(
        service: String,
        feature: String,
        input: Data,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        throw IOSDeviceServiceFailure.unsupported("The fake has no generic channel.")
    }

    func push(_ event: IOSDeviceChannelEvent) {
        let handlers = state.withLock { $0.handlers }
        for handler in handlers { handler(event) }
    }

    func push(batch: IOSDeviceLogBatch) throws {
        push(.element(try JSONEncoder().encode(batch)))
    }

    // MARK: IOSDeviceLogsConnection

    /// The generation's storage and activity signal, as the real connection has them.
    let attachments = IOSDeviceGenerationAttachments()
    let activity = IOSDeviceActivitySignal()

    func selectedApplicationID() async -> String? { state.withLock { $0.script.selectedApplicationID } }

    func deviceServices() throws -> any IOSDeviceServices { self }
    func logServices() throws -> any IOSDeviceLogServices { self }

    // MARK: IOSDeviceLogServices

    func openLogStream(
        pid: UInt32?,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        let channel = Channel()
        let failure = state.withLock { state -> IOSDeviceServiceFailure? in
            state.calls.streamPIDs.append(pid)
            guard state.script.failure == nil else { return state.script.failure }
            state.handlers.append(events)
            state.channels.append(channel)
            return nil
        }
        if let failure { throw failure }
        return channel
    }

    func writeLogArchive(since: Date, sizeLimitBytes: UInt64, to destination: URL) async throws -> Int {
        let outcome = state.withLock { state -> (IOSDeviceServiceFailure?, Int) in
            state.calls.archives.append((since, sizeLimitBytes, destination))
            return (state.script.failure, state.script.archiveBytes)
        }
        if let failure = outcome.0 { throw failure }
        return outcome.1
    }

    // MARK: IOSDeviceServices (apps and processes only)

    func installedApps(includeHidden: Bool) async throws -> [IOSDeviceInstalledApp] {
        state.withLock { $0.script.apps }
    }

    func runningProcesses() async throws -> [IOSDeviceProcess] {
        state.withLock { $0.script.processes }
    }

    func launchApp(
        bundleIdentifier: String,
        arguments: [String],
        environment: [String: String],
        terminateExisting: Bool
    ) async throws -> IOSDeviceLaunchedProcess {
        throw IOSDeviceServiceFailure.unsupported("unused in the log tests")
    }

    func signalProcess(pid: UInt32, signal: IOSDeviceSignal) async throws -> IOSDeviceSignalDelivery {
        throw IOSDeviceServiceFailure.unsupported("unused in the log tests")
    }

    func uninstallApp(bundleIdentifier: String) async throws {
        throw IOSDeviceServiceFailure.unsupported("unused in the log tests")
    }

    func installApp(at url: URL) async throws {
        throw IOSDeviceServiceFailure.unsupported("install is not scripted in the log fake")
    }

    func appDetails(bundleIdentifier: String) async throws -> IOSDeviceAppDetails {
        throw IOSDeviceServiceFailure.unsupported("details are not scripted in the log fake")
    }

    func appIcon(bundleIdentifier: String, side: Int) async throws -> IOSDeviceAppIcon {
        throw IOSDeviceServiceFailure.unsupported("unused in the log tests")
    }

    func listFiles(domain: IOSDeviceFileDomain, path: String) async throws -> [String] {
        throw IOSDeviceServiceFailure.unsupported("unused in the log tests")
    }

    func pullFile(domain: IOSDeviceFileDomain, path: String, to destination: URL) async throws -> Int {
        throw IOSDeviceServiceFailure.unsupported("unused in the log tests")
    }
}

extension IOSDeviceLogEntry {
    static func sample(
        pid: UInt32 = 412,
        level: String = "info",
        message: String = "hello",
        subsystem: String? = "com.example.app"
    ) -> IOSDeviceLogEntry {
        IOSDeviceLogEntry(
            pid: pid,
            threadId: 7,
            timestampMicros: 1_764_000_000_123_456,
            level: level,
            process: "Example",
            processPath: "/private/var/containers/Bundle/Application/X/Example.app/Example",
            image: "Example",
            subsystem: subsystem,
            category: "net",
            message: message
        )
    }
}
