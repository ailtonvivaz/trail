import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailIOSDevice

@Suite("Physical iOS device state tools: wire JSON")
struct IOSDeviceStateServicesJSONTests {
    @Test("A clipboard reply decodes, with a promised text and nulls")
    func decodesTheClipboard() throws {
        let json = #"""
        {"ok":true,"error":null,"pasteboard":{"changeCount":42,"itemCount":2,
         "types":["public.utf8-plain-text","public.png"],"text":"héllo","textPromised":false,
         "promisedCount":1,"errorCount":0}}
        """#
        let snapshot = try IOSDeviceServicesJSON.decodeClipboard(Data(json.utf8))
        #expect(snapshot.text == "héllo")
        #expect(snapshot.changeCount == 42)
        #expect(snapshot.promisedCount == 1)
        // A PNG beside the text: replacing the text would lose it.
        #expect(snapshot.hasContentTextCannotRestore)

        let promised = #"{"ok":true,"error":null,"pasteboard":{"changeCount":null,"itemCount":1,"types":["public.text"],"text":null,"textPromised":true,"promisedCount":1,"errorCount":0}}"#
        let decoded = try IOSDeviceServicesJSON.decodeClipboard(Data(promised.utf8))
        #expect(decoded.text == nil)
        #expect(decoded.textPromised)
        #expect(decoded.changeCount == nil)
    }

    @Test("Plain text alone is something Trail can put back")
    func plainTextIsRestorable() {
        let snapshot = IOSDeviceClipboardSnapshot(itemCount: 1, types: ["public.utf8-plain-text", "public.text"], text: "x")
        #expect(!snapshot.hasContentTextCannotRestore)
    }

    @Test("A configuration reply keeps each wire value as JSON text and the reason of an unreadable setting")
    func decodesTheConfiguration() throws {
        let json = #"""
        {"ok":true,"error":null,
         "settings":{"appearance":"dark","textSize":"medium","reduceMotion":true,
                     "colorFilter":{"filterType":"Protanopia","enabled":true,"intensity":0.5},"somethingNew":1},
         "unreadable":{"reduceTransparency":{"kind":"refused","message":"not allowed"}}}
        """#
        let snapshot = try IOSDeviceServicesJSON.decodeConfiguration(Data(json.utf8))
        #expect(snapshot.values[.appearance] == "\"dark\"")
        #expect(snapshot.values[.textSize] == "\"medium\"")
        #expect(snapshot.values[.reduceMotion] == "true")
        #expect(snapshot.values[.colorFilter] == #"{"enabled":true,"filterType":"Protanopia","intensity":0.5}"#)
        #expect(snapshot.values.count == 4) // the setting this version does not know is dropped
        #expect(snapshot.unreadable[.reduceTransparency] == "not allowed")
    }

    @Test("A failed reply throws the failure of its kind")
    func failedRepliesThrow() {
        let json = #"{"ok":false,"error":{"kind":"unsupported","message":"no hub"}}"#
        #expect(throws: IOSDeviceServiceFailure.unsupported("no hub")) {
            _ = try IOSDeviceServicesJSON.decodeConfiguration(Data(json.utf8))
        }
    }

    @Test("Channel samples decode: sysmon with nulls, graphics")
    func decodesSamples() throws {
        let sysmon = #"{"kind":"sysmon","timestampMicros":7,"system":{"cpuTotalLoad":41.5,"enabledCpus":6},"process":{"pid":412,"name":"Example","cpuUsage":12.5,"physFootprintBytes":52428800,"residentBytes":null,"virtualBytes":null,"threadCount":24,"diskReadBytes":null,"diskWrittenBytes":null}}"#
        let sample = try IOSDeviceSysmonSample.decode(Data(sysmon.utf8))
        #expect(sample.system.cpuTotalLoad == 41.5)
        #expect(sample.process?.pid == 412)
        #expect(sample.process?.physFootprintBytes == 52_428_800)
        #expect(sample.process?.residentBytes == nil)

        let systemOnly = #"{"kind":"sysmon","timestampMicros":8,"system":{"cpuTotalLoad":null,"enabledCpus":null},"process":null}"#
        #expect(try IOSDeviceSysmonSample.decode(Data(systemOnly.utf8)).process == nil)

        let graphics = #"{"kind":"graphics","timestampMicros":9,"fps":59.5,"gpuAllocatedBytes":100,"gpuInUseBytes":60,"gpuDriverInUseBytes":10,"gpuBundle":"Built-In","recoveryCount":0}"#
        let frame = try IOSDeviceGraphicsSample.decode(Data(graphics.utf8))
        #expect(frame.fps == 59.5)
        #expect(frame.gpuBundle == "Built-In")
    }

    @Test("Accessibility ledger keys round-trip to their settings")
    func ledgerKeys() {
        #expect(DeviceRestoreKey.accessibility(.reduceMotion) == .accessibilityReduceMotion)
        #expect(DeviceRestoreKey.accessibility(.appearance).rawValue == "accessibility.appearance")
        for setting in IOSDeviceConfigurationSetting.allCases {
            #expect(DeviceRestoreKey.accessibility(setting).accessibilitySetting == setting)
        }
        #expect(DeviceRestoreKey.clipboardText.accessibilitySetting == nil)
    }
}

/// Records what the restorer wrote back.
private final class RecordingState: IOSDeviceStateToolsConnection, IOSDeviceLocationServices, IOSDeviceClipboardServices,
    IOSDeviceConfigurationServices, Sendable
{
    private let writes = Mutex<[String]>([])
    private let failing: Bool

    init(failing: Bool = false) { self.failing = failing }

    var recorded: [String] { writes.withLock { $0 } }

    var offeredServices: [String] { [] }
    func deviceServices() throws -> any IOSDeviceServices { throw IOSDeviceServiceFailure.unsupported("unused") }
    func locationServices() throws -> any IOSDeviceLocationServices { self }
    func clipboardServices() throws -> any IOSDeviceClipboardServices { self }
    func configurationServices() throws -> any IOSDeviceConfigurationServices { self }
    func performanceServices() throws -> any IOSDevicePerformanceServices {
        throw IOSDeviceServiceFailure.unsupported("unused")
    }

    private func note(_ text: String) throws {
        if failing { throw IOSDeviceServiceFailure.unavailable("gone") }
        writes.withLock { $0.append(text) }
    }

    func simulateLocation(latitude: Double, longitude: Double) async throws { try note("simulate") }
    func clearSimulatedLocation() async throws { try note("clear") }
    func readClipboard() async throws -> IOSDeviceClipboardSnapshot { IOSDeviceClipboardSnapshot() }
    func writeClipboardText(_ text: String) async throws { try note("clipboard=\(text)") }
    func openClipboardChanges(
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel { throw IOSDeviceServiceFailure.unsupported("unused") }
    func readSettings() async throws -> IOSDeviceConfigurationSnapshot { IOSDeviceConfigurationSnapshot(values: [:]) }
    func applySetting(_ setting: IOSDeviceConfigurationSetting, valueJSON: String) async throws {
        try note("\(setting.rawValue)=\(valueJSON)")
    }
}

@Suite("Physical iOS device restore")
struct IOSDeviceStateRestorerTests {
    private func entry(_ key: DeviceRestoreKey, _ original: some Encodable) throws -> DeviceRestoreEntry {
        DeviceRestoreEntry(
            key: key,
            original: try JSONEncoder().encode(original),
            lifetime: .session,
            owner: "daemon",
            sessionID: "s1",
            recordedAt: Date(timeIntervalSince1970: 1)
        )
    }

    @Test("The clipboard is written back with the text the device had; none puts back an empty text")
    func restoresTheClipboard() async throws {
        let state = RecordingState()
        try await IOSDeviceStateRestorer.apply(
            try entry(.clipboardText, IOSDeviceClipboardRestore(text: "before")), connection: state
        )
        try await IOSDeviceStateRestorer.apply(
            try entry(.clipboardText, IOSDeviceClipboardRestore(text: nil)), connection: state
        )
        #expect(state.recorded == ["clipboard=before", "clipboard="])
    }

    @Test("A location entry clears the simulation")
    func restoresLocation() async throws {
        let state = RecordingState()
        try await IOSDeviceStateRestorer.apply(
            try entry(.locationSimulation, IOSDeviceLocationRestore()), connection: state
        )
        #expect(state.recorded == ["clear"])
    }

    @Test("An accessibility entry writes the raw wire value back")
    func restoresASetting() async throws {
        let state = RecordingState()
        let original = IOSDeviceConfigurationRestore(setting: .textSize, valueJSON: "\"some-new-size\"")
        try await IOSDeviceStateRestorer.apply(try entry(.accessibility(.textSize), original), connection: state)
        #expect(state.recorded == ["textSize=\"some-new-size\""])
    }

    @Test("A key this connection never records is refused, so the entry stays visible as pending")
    func refusesAnAlienKey() async throws {
        let state = RecordingState()
        await #expect(throws: TrailError.self) {
            try await IOSDeviceStateRestorer.apply(
                try entry(DeviceRestoreKey(rawValue: "android.ime"), IOSDeviceLocationRestore()), connection: state
            )
        }
        #expect(state.recorded.isEmpty)
    }

    @Test("A restore that cannot reach the device throws, so the coordinator keeps the entry")
    func failureThrows() async throws {
        let state = RecordingState(failing: true)
        await #expect(throws: IOSDeviceServiceFailure.self) {
            try await IOSDeviceStateRestorer.apply(
                try entry(.locationSimulation, IOSDeviceLocationRestore()), connection: state
            )
        }
    }
}
