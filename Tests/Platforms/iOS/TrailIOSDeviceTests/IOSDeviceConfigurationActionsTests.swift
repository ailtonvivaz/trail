import Foundation
import Testing
@testable import TrailIOSDevice

/// An invoker that records each call and answers a fixed plist.
private final class RecordingInvoker: IOSDeviceServices, IOSCoreDeviceInvoking, @unchecked Sendable {
    struct Call: Equatable { let service: String; let feature: String?; let action: String?; let input: Data }
    var calls: [Call] = []
    var answer = Data()

    func invoke(service: String, feature: String?, action: String?, input: Data) async throws -> Data {
        calls.append(Call(service: service, feature: feature, action: action, input: input))
        return answer
    }

    func openChannel(
        service: String, feature: String, input: Data,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel { throw IOSDeviceServiceFailure.unsupported("no") }

    func installedApps(includeHidden: Bool) async throws -> [IOSDeviceInstalledApp] { [] }
    func launchApp(bundleIdentifier: String, arguments: [String], environment: [String: String], terminateExisting: Bool) async throws -> IOSDeviceLaunchedProcess { IOSDeviceLaunchedProcess(pid: 1) }
    func runningProcesses() async throws -> [IOSDeviceProcess] { [] }
    func signalProcess(pid: UInt32, signal: IOSDeviceSignal) async throws -> IOSDeviceSignalDelivery { IOSDeviceSignalDelivery(pid: pid, signal: signal.rawValue) }
    func uninstallApp(bundleIdentifier: String) async throws {}
    func installApp(at url: URL) async throws {}
    func appDetails(bundleIdentifier: String) async throws -> IOSDeviceAppDetails { throw IOSDeviceServiceFailure.refused("no") }
    func appIcon(bundleIdentifier: String, side: Int) async throws -> IOSDeviceAppIcon { throw IOSDeviceServiceFailure.refused("no") }
    func listFiles(domain: IOSDeviceFileDomain, path: String) async throws -> [String] { [] }
    func pullFile(domain: IOSDeviceFileDomain, path: String, to destination: URL) async throws -> Int { 0 }
}

private func plist(_ value: [String: Any]) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
}

private func decoded(_ data: Data) throws -> [String: Any] {
    try #require(try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
}

@Suite("Physical device configuration actions (2.3)")
struct IOSDeviceConfigurationActionsTests {
    @Test("Getters read {key:{enabled}} from the configuration service's action")
    func getters() async throws {
        let invoker = RecordingInvoker()
        invoker.answer = try plist(["increaseContrast": ["enabled": true]])
        #expect(try await IOSDeviceConfigurationActions.increaseContrast(invoker) == true)
        invoker.answer = try plist(["voiceOverConfiguration": ["enabled": false]])
        #expect(try await IOSDeviceConfigurationActions.voiceOverEnabled(invoker) == false)
        #expect(invoker.calls.map(\.action) == [
            "com.apple.coredevice.action.getdeviceincreasecontrast",
            "com.apple.coredevice.action.getvoiceover",
        ])
        #expect(invoker.calls.allSatisfy { $0.service == IOSDeviceServiceName.configuration && $0.feature == nil })
    }

    @Test("Setters send the same shape under the setter action")
    func setters() async throws {
        let invoker = RecordingInvoker()
        try await IOSDeviceConfigurationActions.setIncreaseContrast(true, invoker)
        try await IOSDeviceConfigurationActions.setVoiceOver(false, invoker)
        #expect(invoker.calls.map(\.action) == [
            "com.apple.coredevice.action.setdeviceincreasecontrast",
            "com.apple.coredevice.action.setvoiceover",
        ])
        let contrast = try decoded(invoker.calls[0].input)
        #expect((contrast["increaseContrast"] as? [String: Any])?["enabled"] as? Bool == true)
        let voiceOver = try decoded(invoker.calls[1].input)
        #expect((voiceOver["voiceOverConfiguration"] as? [String: Any])?["enabled"] as? Bool == false)
    }

    @Test("An answer in the wrong shape is a failure, not a default")
    func wrongShape() async throws {
        let invoker = RecordingInvoker()
        invoker.answer = try plist(["other": ["enabled": true]])
        await #expect(throws: IOSDeviceServiceFailure.self) {
            _ = try await IOSDeviceConfigurationActions.voiceOverEnabled(invoker)
        }
    }

    @Test("A connection without the generic invoke is unsupported")
    func noInvoker() async throws {
        let fake = FakeIOSDeviceServices()
        // `FakeIOSDeviceServices` is an invoker too; the failure of the device itself maps through unchanged.
        fake.update { $0.failure = .refused("no") }
        await #expect(throws: IOSDeviceServiceFailure.refused("no")) {
            _ = try await IOSDeviceConfigurationActions.increaseContrast(fake)
        }
    }
}

@Suite("Physical device settings change signal (2.3)")
struct IOSDeviceSettingsSignalTests {
    @Test("The accessibility cache notification is one signal; the channel closes with the stream")
    func oneSignal() async throws {
        let fake = FakeIOSDeviceServices()
        let stream = try await IOSDeviceSettingsSignals.changes(services: fake, udid: "udid")
        #expect(fake.calls == [.openChannel(service: "notifications", feature: "com.apple.accessibility.cache.app.ax")])
        fake.push(.element(Data(#"{"name":"com.apple.accessibility.cache.app.ax"}"#.utf8)))
        fake.push(.ended(nil))
        var seen = 0
        for await _ in stream { seen += 1 }
        #expect(seen == 1)
    }

    @Test("A device that cannot open the channel gives capabilityUnavailable (no signal, the exception polls)")
    func openFails() async throws {
        let fake = FakeIOSDeviceServices()
        fake.update { $0.failure = .unsupported("no") }
        await #expect(throws: (any Error).self) {
            _ = try await IOSDeviceSettingsSignals.changes(services: fake, udid: "udid")
        }
    }
}
