import Foundation
import Synchronization
import TrailIOSDevice
import TrailRuntime
@testable import TrailIOSDeviceTools

/// A scripted device for the state tools' tests (T2): location, clipboard, settings and performance channels.
final class FakeIOSDeviceState: IOSDeviceStateToolsConnection, IOSDeviceLocationServices, IOSDeviceClipboardServices,
    IOSDeviceConfigurationServices, IOSDevicePerformanceServices, IOSDeviceMultiTouchSending, Sendable
{
    final class Channel: IOSDeviceChannel, Sendable {
        private let closes = Mutex(0)
        var closeCount: Int { closes.withLock { $0 } }
        func close() async throws { closes.withLock { $0 += 1 } }
    }

    struct Script: Sendable {
        var offeredServices = [
            IOSDeviceServiceName.instruments, IOSDeviceServiceName.pasteboard, IOSDeviceServiceName.configuration,
        ]
        var clipboard = IOSDeviceClipboardSnapshot(changeCount: 1, itemCount: 1, types: ["public.utf8-plain-text"], text: "before")
        var settings = IOSDeviceConfigurationSnapshot(values: [
            .appearance: "\"light\"",
            .textSize: "\"large\"",
            .reduceMotion: "false",
            .reduceTransparency: "false",
            .showBorders: "false",
            .colorFilter: #"{"enabled":false,"filterType":null,"intensity":null}"#,
        ])
        /// Thrown by every call when set.
        var failure: IOSDeviceServiceFailure?
        /// Thrown by `sendTouchContacts` when set.
        var inputFailure: IOSDeviceInputFailure?
        /// Samples the channels push right after they open.
        var sysmon: [IOSDeviceSysmonSample] = []
        var graphics: [IOSDeviceGraphicsSample] = []
        var apps: [IOSDeviceInstalledApp] = []
        var processes: [IOSDeviceProcess] = []
        /// The two settings only the generic actions carry (`nil` = the getter fails).
        var increaseContrast: Bool? = false
        var voiceOver: Bool? = false
        /// Whether VoiceOver reads host touches (false = iOS 26).
        var voiceOverReadsHostTouch = true
    }

    enum Call: Sendable, Hashable {
        case simulate(Double, Double)
        case clear
        case readClipboard
        case writeClipboard(String)
        case readSettings
        case applySetting(IOSDeviceConfigurationSetting, String)
        case openSysmon(pid: UInt32?)
        case openGraphics
        case openClipboardChanges
    }

    private struct State: Sendable {
        var script = Script()
        var calls: [Call] = []
        var channels: [Channel] = []
        var invocations: [String] = []
        var sentTouchFrames: [[IOSDeviceTouchContact]] = []
        var sentKeyChords: [[UInt16]] = []
        var clipboardHandler: (@Sendable (IOSDeviceChannelEvent) -> Void)?
    }

    private let state = Mutex(State())
    let attachments = IOSDeviceGenerationAttachments()

    /// The generic actions asked of the device, in order (the full action identifiers).
    var invocations: [String] { state.withLock { $0.invocations } }

    init(_ script: Script = Script()) {
        state.withLock { $0.script = script }
    }

    var calls: [Call] { state.withLock { $0.calls } }
    var channels: [Channel] { state.withLock { $0.channels } }

    func setFailure(_ failure: IOSDeviceServiceFailure?) {
        state.withLock { $0.script.failure = failure }
    }

    /// The user changing a setting on the iPhone itself: lands without being a call Trail made.
    func changeSettingOnDevice(_ setting: IOSDeviceConfigurationSetting, valueJSON: String) {
        state.withLock { state in
            var values = state.script.settings.values
            values[setting] = valueJSON
            state.script.settings = IOSDeviceConfigurationSnapshot(values: values, unreadable: state.script.settings.unreadable)
        }
    }

    func pushClipboardChange() {
        let handler = state.withLock { $0.clipboardHandler }
        handler?(.element(Data("{}".utf8)))
    }

    private func record(_ call: Call) throws {
        let failure = state.withLock { state -> IOSDeviceServiceFailure? in
            state.calls.append(call)
            return state.script.failure
        }
        if let failure { throw failure }
    }

    // MARK: IOSDeviceStateToolsConnection

    var offeredServices: [String] { state.withLock { $0.script.offeredServices } }
    func deviceServices() throws -> any IOSDeviceServices {
        let script = state.withLock { $0.script }
        var logs = FakeIOSDeviceLogs.Script(apps: script.apps, processes: script.processes)
        logs.invoke = { [self] action, input in try self.invokeAction(action, input) }
        return FakeIOSDeviceLogs(logs)
    }
    func locationServices() throws -> any IOSDeviceLocationServices { self }
    func clipboardServices() throws -> any IOSDeviceClipboardServices { self }
    func configurationServices() throws -> any IOSDeviceConfigurationServices { self }
    func performanceServices() throws -> any IOSDevicePerformanceServices { self }

    func sendTouchContacts(_ contacts: [IOSDeviceTouchContact]) async throws {
        let failure = state.withLock { state -> IOSDeviceInputFailure? in
            if let failure = state.script.inputFailure { return failure }
            state.sentTouchFrames.append(contacts)
            return nil
        }
        if let failure { throw failure }
    }

    func sendKeyChord(_ usages: [UInt16]) async throws {
        let failure = state.withLock { state -> IOSDeviceInputFailure? in
            if let failure = state.script.inputFailure { return failure }
            state.sentKeyChords.append(usages)
            return nil
        }
        if let failure { throw failure }
    }

    var voiceOverReadsHostTouch: Bool { state.withLock { $0.script.voiceOverReadsHostTouch } }

    /// The key chords sent, in order.
    var sentKeyChords: [[UInt16]] { state.withLock { $0.sentKeyChords } }

    // MARK: Location

    func simulateLocation(latitude: Double, longitude: Double) async throws {
        try record(.simulate(latitude, longitude))
    }

    func clearSimulatedLocation() async throws {
        try record(.clear)
    }

    // MARK: Clipboard

    func readClipboard() async throws -> IOSDeviceClipboardSnapshot {
        try record(.readClipboard)
        return state.withLock { $0.script.clipboard }
    }

    func writeClipboardText(_ text: String) async throws {
        try record(.writeClipboard(text))
        state.withLock { state in
            state.script.clipboard = IOSDeviceClipboardSnapshot(
                changeCount: (state.script.clipboard.changeCount ?? 0) + 1,
                itemCount: 1,
                types: ["public.utf8-plain-text"],
                text: text
            )
        }
    }

    func openClipboardChanges(
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try record(.openClipboardChanges)
        let channel = Channel()
        state.withLock { state in
            state.channels.append(channel)
            state.clipboardHandler = events
        }
        return channel
    }

    // MARK: Generic actions

    private static func plist(_ value: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
    }

    private func invokeAction(_ action: String, _ input: Data) throws -> Data {
        let prefix = "com.apple.coredevice.action."
        let name = action.hasPrefix(prefix) ? String(action.dropFirst(prefix.count)) : action
        let table: [String: (key: String, isSet: Bool)] = [
            "getdeviceincreasecontrast": ("increaseContrast", false),
            "setdeviceincreasecontrast": ("increaseContrast", true),
            "getvoiceover": ("voiceOverConfiguration", false),
            "setvoiceover": ("voiceOverConfiguration", true),
        ]
        guard let entry = table[name] else { throw IOSDeviceServiceFailure.refused("unknown action") }
        let isContrast = entry.key == "increaseContrast"
        let failure: IOSDeviceServiceFailure? = state.withLock { state in
            state.invocations.append(action)
            return state.script.failure
        }
        if let failure { throw failure }
        if entry.isSet {
            guard let root = try PropertyListSerialization.propertyList(from: input, options: [], format: nil) as? [String: Any],
                  let inner = root[entry.key] as? [String: Any], let enabled = inner["enabled"] as? Bool
            else { throw IOSDeviceServiceFailure.rejected("bad input") }
            state.withLock { state in
                if isContrast { state.script.increaseContrast = enabled } else { state.script.voiceOver = enabled }
            }
            return Data()
        }
        let current = state.withLock { isContrast ? $0.script.increaseContrast : $0.script.voiceOver }
        guard let current else { throw IOSDeviceServiceFailure.refused("getter refused") }
        return try Self.plist([entry.key: ["enabled": current]])
    }

    // MARK: Settings

    func readSettings() async throws -> IOSDeviceConfigurationSnapshot {
        try record(.readSettings)
        return state.withLock { $0.script.settings }
    }

    func applySetting(_ setting: IOSDeviceConfigurationSetting, valueJSON: String) async throws {
        try record(.applySetting(setting, valueJSON))
        if setting == .increaseContrast {
            // Not in the typed read (no getter there): the generic getter shows it.
            state.withLock { $0.script.increaseContrast = valueJSON == "true" }
            return
        }
        state.withLock { state in
            var values = state.script.settings.values
            values[setting] = valueJSON
            state.script.settings = IOSDeviceConfigurationSnapshot(
                values: values,
                unreadable: state.script.settings.unreadable
            )
        }
    }

    // MARK: Performance

    func openSysmon(
        pid: UInt32?,
        intervalMilliseconds: UInt32,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try record(.openSysmon(pid: pid))
        let (channel, samples) = state.withLock { state -> (Channel, [IOSDeviceSysmonSample]) in
            let channel = Channel()
            state.channels.append(channel)
            return (channel, state.script.sysmon)
        }
        for sample in samples {
            events(.element(try JSONEncoder().encode(EncodableSysmon(sample))))
        }
        return channel
    }

    func openGraphics(
        intervalMilliseconds: UInt32,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try record(.openGraphics)
        let (channel, samples) = state.withLock { state -> (Channel, [IOSDeviceGraphicsSample]) in
            let channel = Channel()
            state.channels.append(channel)
            return (channel, state.script.graphics)
        }
        for sample in samples {
            events(.element(try JSONEncoder().encode(EncodableGraphics(sample))))
        }
        return channel
    }
}

/// The wire form of the samples (the library's JSON), so the tests exercise the same decoder the FFI uses.
private struct EncodableSysmon: Encodable {
    let sample: IOSDeviceSysmonSample
    init(_ sample: IOSDeviceSysmonSample) { self.sample = sample }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(sample.timestampMicros, forKey: .timestampMicros)
        var system = container.nestedContainer(keyedBy: SystemKeys.self, forKey: .system)
        try system.encodeIfPresent(sample.system.cpuTotalLoad, forKey: .cpuTotalLoad)
        try system.encodeIfPresent(sample.system.enabledCpus, forKey: .enabledCpus)
        if let process = sample.process {
            var nested = container.nestedContainer(keyedBy: ProcessKeys.self, forKey: .process)
            try nested.encode(process.pid, forKey: .pid)
            try nested.encodeIfPresent(process.name, forKey: .name)
            try nested.encodeIfPresent(process.cpuUsage, forKey: .cpuUsage)
            try nested.encodeIfPresent(process.physFootprintBytes, forKey: .physFootprintBytes)
            try nested.encodeIfPresent(process.residentBytes, forKey: .residentBytes)
            try nested.encodeIfPresent(process.virtualBytes, forKey: .virtualBytes)
            try nested.encodeIfPresent(process.threadCount, forKey: .threadCount)
            try nested.encodeIfPresent(process.diskReadBytes, forKey: .diskReadBytes)
            try nested.encodeIfPresent(process.diskWrittenBytes, forKey: .diskWrittenBytes)
        } else {
            try container.encodeNil(forKey: .process)
        }
    }

    private enum Keys: String, CodingKey { case timestampMicros, system, process }
    private enum SystemKeys: String, CodingKey { case cpuTotalLoad, enabledCpus }
    private enum ProcessKeys: String, CodingKey {
        case pid, name, cpuUsage, physFootprintBytes, residentBytes, virtualBytes, threadCount, diskReadBytes,
             diskWrittenBytes
    }
}

private struct EncodableGraphics: Encodable {
    let timestampMicros: Int64
    let fps: Double?
    let gpuAllocatedBytes: UInt64
    let gpuInUseBytes: UInt64
    let gpuDriverInUseBytes: UInt64
    let gpuBundle: String
    let recoveryCount: UInt64

    init(_ sample: IOSDeviceGraphicsSample) {
        timestampMicros = sample.timestampMicros
        fps = sample.fps
        gpuAllocatedBytes = sample.gpuAllocatedBytes
        gpuInUseBytes = sample.gpuInUseBytes
        gpuDriverInUseBytes = sample.gpuDriverInUseBytes
        gpuBundle = sample.gpuBundle
        recoveryCount = sample.recoveryCount
    }
}

/// Records what the providers ask of the change guard, in order.
final class FakeChangeGuard: IOSDeviceChangeGuarding, Sendable {
    enum Event: Sendable, Hashable {
        case confirm(ConfirmableEffect)
        case record(DeviceRestoreKey, Data)
        case forget(DeviceRestoreKey)
    }

    private struct State: Sendable {
        var events: [Event] = []
        var confirms = true
        var lastSummary = ""
    }

    private let state: Mutex<State>

    init(confirms: Bool = true) {
        state = Mutex(State(confirms: confirms))
    }

    var events: [Event] { state.withLock { $0.events } }
    var lastSummary: String { state.withLock { $0.lastSummary } }

    func confirm(_ request: ConfirmationRequest) async throws {
        let allowed = state.withLock { state -> Bool in
            state.lastSummary = request.summary
            if state.confirms { state.events.append(.confirm(request.effect)) }
            return state.confirms
        }
        guard allowed else { throw TrailError.confirmationRequired(request) }
    }

    func recordRestore<Value: Encodable & Sendable>(_ key: DeviceRestoreKey, original: Value) async throws {
        let data = try JSONEncoder().encode(original)
        state.withLock { $0.events.append(.record(key, data)) }
    }

    func forgetRestore(_ key: DeviceRestoreKey) async throws {
        state.withLock { $0.events.append(.forget(key)) }
    }
}
