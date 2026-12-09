import Foundation
import Synchronization
import Testing
@testable import TrailIOSDevice

/// A scripted `IOSDeviceServices` + `IOSCoreDeviceInvoking` for the providers' tests (T1-a2 onwards): answers what
/// the test set up and records what was asked, in order.
final class FakeIOSDeviceServices: IOSDeviceServices, IOSCoreDeviceInvoking, Sendable {
    enum Call: Sendable, Hashable {
        case installedApps(includeHidden: Bool)
        case launch(bundleIdentifier: String, arguments: [String], environment: [String: String], terminateExisting: Bool)
        case processes
        case foregroundProcesses
        case signal(pid: UInt32, signal: IOSDeviceSignal)
        case uninstall(bundleIdentifier: String)
        case icon(bundleIdentifier: String, side: Int)
        case install(URL)
        case details(bundleIdentifier: String)
        case listFiles(IOSDeviceFileDomain, path: String)
        case pullFile(IOSDeviceFileDomain, path: String, destination: URL)
        case invoke(service: String, feature: String?, action: String?)
        case openChannel(service: String, feature: String)
    }

    struct Script: Sendable {
        var apps: [IOSDeviceInstalledApp] = []
        var processes: [IOSDeviceProcess] = []
        var foregroundProcesses: [IOSDeviceForegroundProcess] = []
        var launched = IOSDeviceLaunchedProcess(pid: 100)
        var entries: [String] = []
        /// Answered by `appDetails` for every bundle identifier (`nil` = the app is not installed: refused).
        var details: IOSDeviceAppDetails?
        var pulledBytes = 0
        var icon = IOSDeviceAppIcon(png: Data([0x89]), pixelWidth: 60, pixelHeight: 60, isPlaceholder: false)
        var invokeOutput = Data()
        /// Thrown by every call when set.
        var failure: IOSDeviceServiceFailure?
    }

    private struct State: Sendable {
        var script = Script()
        var calls: [Call] = []
        var channelHandlers: [@Sendable (IOSDeviceChannelEvent) -> Void] = []
        var closedChannels = 0
        var invokeInputs: [Data] = []
    }

    private let state = Mutex(State())

    init(_ script: Script = Script()) {
        state.withLock { $0.script = script }
    }

    var calls: [Call] { state.withLock { $0.calls } }
    /// The input plists of every `invoke`, in order.
    var invokeInputs: [Data] { state.withLock { $0.invokeInputs } }
    var closedChannelCount: Int { state.withLock { $0.closedChannels } }

    func update(_ change: (inout Script) -> Void) {
        state.withLock { change(&$0.script) }
    }

    /// Pushes an event to every channel opened so far (what the generation's thread would do).
    func push(_ event: IOSDeviceChannelEvent) {
        let handlers = state.withLock { $0.channelHandlers }
        for handler in handlers { handler(event) }
    }

    private func record(_ call: Call) throws -> Script {
        let script = state.withLock { state in
            state.calls.append(call)
            return state.script
        }
        if let failure = script.failure { throw failure }
        return script
    }

    func installedApps(includeHidden: Bool) async throws -> [IOSDeviceInstalledApp] {
        try record(.installedApps(includeHidden: includeHidden)).apps
    }

    func launchApp(
        bundleIdentifier: String,
        arguments: [String],
        environment: [String: String],
        terminateExisting: Bool
    ) async throws -> IOSDeviceLaunchedProcess {
        try record(.launch(
            bundleIdentifier: bundleIdentifier, arguments: arguments, environment: environment,
            terminateExisting: terminateExisting
        )).launched
    }

    func runningProcesses() async throws -> [IOSDeviceProcess] {
        try record(.processes).processes
    }

    func foregroundProcesses() async throws -> [IOSDeviceForegroundProcess] {
        try record(.foregroundProcesses).foregroundProcesses
    }

    func signalProcess(pid: UInt32, signal: IOSDeviceSignal) async throws -> IOSDeviceSignalDelivery {
        _ = try record(.signal(pid: pid, signal: signal))
        return IOSDeviceSignalDelivery(pid: pid, signal: signal.rawValue)
    }

    func uninstallApp(bundleIdentifier: String) async throws {
        _ = try record(.uninstall(bundleIdentifier: bundleIdentifier))
    }

    func installApp(at url: URL) async throws {
        _ = try record(.install(url))
    }

    func appDetails(bundleIdentifier: String) async throws -> IOSDeviceAppDetails {
        guard let details = try record(.details(bundleIdentifier: bundleIdentifier)).details else {
            throw IOSDeviceServiceFailure.refused("\(bundleIdentifier) is not installed")
        }
        return details
    }

    func appIcon(bundleIdentifier: String, side: Int) async throws -> IOSDeviceAppIcon {
        try record(.icon(bundleIdentifier: bundleIdentifier, side: side)).icon
    }

    func listFiles(domain: IOSDeviceFileDomain, path: String) async throws -> [String] {
        try record(.listFiles(domain, path: path)).entries
    }

    func pullFile(domain: IOSDeviceFileDomain, path: String, to destination: URL) async throws -> Int {
        try record(.pullFile(domain, path: path, destination: destination)).pulledBytes
    }

    func invoke(service: String, feature: String?, action: String?, input: Data) async throws -> Data {
        state.withLock { $0.invokeInputs.append(input) }
        return try record(.invoke(service: service, feature: feature, action: action)).invokeOutput
    }

    func openChannel(
        service: String,
        feature: String,
        input: Data,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        _ = try record(.openChannel(service: service, feature: feature))
        state.withLock { $0.channelHandlers.append(events) }
        return FakeChannel(owner: self)
    }

    fileprivate func channelClosed() {
        state.withLock { $0.closedChannels += 1 }
    }

    private struct FakeChannel: IOSDeviceChannel {
        let owner: FakeIOSDeviceServices

        func close() async throws { owner.channelClosed() }
    }
}

@Suite("The scripted device-tools fake")
struct FakeIOSDeviceServicesTests {
    @Test("It answers its script, records the calls in order and fails every call when told to")
    func scriptsAndRecords() async throws {
        let fake = FakeIOSDeviceServices(.init(apps: [IOSDeviceInstalledApp(bundleIdentifier: "a", name: "A", path: "/a")]))
        #expect(try await fake.installedApps(includeHidden: true).map(\.bundleIdentifier) == ["a"])
        _ = try await fake.signalProcess(pid: 7, signal: .terminate)
        #expect(fake.calls == [.installedApps(includeHidden: true), .signal(pid: 7, signal: .terminate)])

        fake.update { $0.failure = .refused("no") }
        await #expect(throws: IOSDeviceServiceFailure.refused("no")) { try await fake.runningProcesses() }
    }

    @Test("A channel delivers pushed events until closed and counts its close")
    func channelEvents() async throws {
        let fake = FakeIOSDeviceServices()
        let received = Mutex<[IOSDeviceChannelEvent]>([])
        let channel = try await fake.openChannel(service: "s", feature: "f", input: Data()) { event in
            received.withLock { $0.append(event) }
        }
        fake.push(.element(Data("1".utf8)))
        fake.push(.ended(nil))
        try await channel.close()
        #expect(received.withLock { $0 } == [.element(Data("1".utf8)), .ended(nil)])
        #expect(fake.closedChannelCount == 1)
    }
}
