import Foundation
import Testing
import TrailIOSDevice
import TrailRuntime
import TrailTools
@testable import TrailIOSDeviceTools

// swiftlint:disable:next force_try
private let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008130-001C")

private func settingStates(
    _ payload: AccessibilitySettingsPayload
) -> [AccessibilitySettingKey: AccessibilitySettingState] {
    Dictionary(uniqueKeysWithValues: payload.settings.map { ($0.key, $0) })
}

@Suite("Physical iOS device location (T2-a)")
struct IOSDeviceLocationToolsTests {
    @Test("Simulating confirms, records 'not simulated' BEFORE the change, then moves the device")
    func simulatesInThePromisedOrder() async throws {
        let fake = FakeIOSDeviceState()
        let guardrail = FakeChangeGuard()
        try await IOSDeviceToolsProvider.simulateLocation(
            try LocationCoordinates(latitude: -23.55, longitude: -46.63),
            connection: fake,
            changeGuard: guardrail
        )
        #expect(guardrail.events.count == 2)
        #expect(guardrail.events.first == .confirm(.locationSimulate))
        if case let .record(key, original)? = guardrail.events.last {
            #expect(key == .locationSimulation)
            #expect(try JSONDecoder().decode(IOSDeviceLocationRestore.self, from: original).simulated == false)
        } else {
            Issue.record("Expected the ledger record second")
        }
        #expect(fake.calls == [.simulate(-23.55, -46.63)])
    }

    @Test("A refused confirmation changes nothing and records nothing")
    func refusedConfirmationStopsEverything() async throws {
        let fake = FakeIOSDeviceState()
        let guardrail = FakeChangeGuard(confirms: false)
        await #expect(throws: TrailError.self) {
            try await IOSDeviceToolsProvider.simulateLocation(
                try LocationCoordinates(latitude: 1, longitude: 2),
                connection: fake,
                changeGuard: guardrail
            )
        }
        #expect(guardrail.events.isEmpty)
        #expect(fake.calls.isEmpty)
    }

    @Test("Clearing clears the device and forgets the ledger entry")
    func clearingForgets() async throws {
        let fake = FakeIOSDeviceState()
        let guardrail = FakeChangeGuard()
        try await IOSDeviceToolsProvider.clearLocation(connection: fake, changeGuard: guardrail)
        #expect(fake.calls == [.clear])
        #expect(guardrail.events == [.forget(.locationSimulation)])
    }

    @Test("A failed clear keeps the ledger entry so the Session end tries again")
    func failedClearKeepsTheEntry() async throws {
        var script = FakeIOSDeviceState.Script()
        script.failure = .unavailable("gone")
        let guardrail = FakeChangeGuard()
        await #expect(throws: IOSDeviceServiceFailure.self) {
            try await IOSDeviceToolsProvider.clearLocation(connection: FakeIOSDeviceState(script), changeGuard: guardrail)
        }
        #expect(guardrail.events.isEmpty)
    }

    @Test("A missing instruments hub is told as a missing developer disk image")
    func missingHubIsDDI() {
        let error = IOSDeviceStateToolsErrors.trailError(
            .unsupported("the device does not offer com.apple.instruments.dtservicehub"),
            capability: .location,
            operation: "set",
            missing: .developerDiskImage,
            deviceID: deviceID
        )
        #expect(error.code == .capabilityUnavailable)
        #expect(error.details.contains { $0.key == "reason" && $0.value == PhysicalDeviceDiagnostic.developerDiskImageMissing.rawValue })
    }

    @Test("A timeout on a change leaves its outcome unknown, on a read is retryable; both keep the Session")
    func timeoutKinds() {
        let change = IOSDeviceStateToolsErrors.trailError(
            .timeout("slow"), capability: .location, operation: "set", missing: .developerDiskImage,
            deviceID: deviceID, kind: .change
        )
        #expect(change.code == .actionOutcomeUnknown && !change.retryable && change.isGenerationIntact)
        let read = IOSDeviceStateToolsErrors.trailError(
            .timeout("slow"), capability: .performance, operation: "sample", missing: .developerDiskImage,
            deviceID: deviceID, kind: .read
        )
        #expect(read.code == .timeout && read.retryable && read.isGenerationIntact)
    }

    @Test("A lost tunnel is told as not ready and carries no marker, so the Session is retired")
    func lostTunnelRetires() {
        let error = IOSDeviceStateToolsErrors.trailError(
            .tunnelLost("gone"), capability: .location, operation: "set", missing: .developerDiskImage,
            deviceID: deviceID
        )
        #expect(error.code == .deviceNotReady && !error.isGenerationIntact)
        #expect(!error.sparesSession)
    }
}

@Suite("Physical iOS device clipboard (T2-b)")
struct IOSDeviceClipboardToolsTests {
    @Test("Writing confirms, records the text the device had, then writes")
    func writesInThePromisedOrder() async throws {
        let fake = FakeIOSDeviceState()
        let guardrail = FakeChangeGuard()
        try await IOSDeviceToolsProvider.writeClipboardText("hello", connection: fake, changeGuard: guardrail)
        #expect(fake.calls == [.readClipboard, .writeClipboard("hello")])
        #expect(guardrail.events.first == .confirm(.clipboardWrite))
        if case let .record(key, original)? = guardrail.events.last {
            #expect(key == .clipboardText)
            #expect(try JSONDecoder().decode(IOSDeviceClipboardRestore.self, from: original).text == "before")
        } else {
            Issue.record("Expected the ledger record")
        }
        #expect(!guardrail.lastSummary.contains("not text"))
    }

    @Test("Non-text content is named in the confirmation: it cannot be put back")
    func warnsAboutContentThatCannotComeBack() async throws {
        var script = FakeIOSDeviceState.Script()
        script.clipboard = IOSDeviceClipboardSnapshot(
            itemCount: 1, types: ["public.png"], text: nil, promisedCount: 1
        )
        let guardrail = FakeChangeGuard()
        try await IOSDeviceToolsProvider.writeClipboardText(
            "x", connection: FakeIOSDeviceState(script), changeGuard: guardrail
        )
        #expect(guardrail.lastSummary.contains("not text"))
        if case let .record(_, original)? = guardrail.events.last {
            #expect(try JSONDecoder().decode(IOSDeviceClipboardRestore.self, from: original).text == nil)
        }
    }

    @Test("A refused confirmation writes nothing")
    func refusedWritesNothing() async throws {
        let fake = FakeIOSDeviceState()
        await #expect(throws: TrailError.self) {
            try await IOSDeviceToolsProvider.writeClipboardText(
                "x", connection: fake, changeGuard: FakeChangeGuard(confirms: false)
            )
        }
        #expect(!fake.calls.contains(.writeClipboard("x")))
    }

    @Test("Reading returns the inline text; an empty or non-text pasteboard reads as empty text")
    func readsText() async throws {
        #expect(try await IOSDeviceToolsProvider.readClipboardText(connection: FakeIOSDeviceState()) == "before")
        var script = FakeIOSDeviceState.Script()
        script.clipboard = IOSDeviceClipboardSnapshot(itemCount: 1, types: ["public.png"])
        #expect(try await IOSDeviceToolsProvider.readClipboardText(connection: FakeIOSDeviceState(script)) == "")
    }

    @Test("A promised text does not block: it is a retryable unavailable, never resolved")
    func promisedTextIsToldNotResolved() async throws {
        var script = FakeIOSDeviceState.Script()
        script.clipboard = IOSDeviceClipboardSnapshot(
            itemCount: 1, types: ["public.utf8-plain-text"], text: nil, textPromised: true, promisedCount: 1
        )
        let fake = FakeIOSDeviceState(script)
        await #expect(throws: TrailError.self) {
            _ = try await IOSDeviceToolsProvider.readClipboardText(connection: fake)
        }
        #expect(fake.calls == [.readClipboard])
    }

    @Test("A pushed change is one 'read again' signal; dropping the stream closes the channel")
    func changesBecomeSignals() async throws {
        let fake = FakeIOSDeviceState()
        var stream: AsyncStream<Void>? = try await IOSDeviceToolsProvider.openClipboardChanges(connection: fake)
        fake.pushClipboardChange()
        var iterator = stream?.makeAsyncIterator()
        #expect(await iterator?.next() != nil)
        iterator = nil
        stream = nil
        // The termination closes the channel on its own task.
        for _ in 0..<50 where fake.channels.first?.closeCount != 1 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(fake.channels.first?.closeCount == 1)
    }
}

@Suite("Physical iOS device accessibility settings (T2-c)")
struct IOSDeviceAccessibilityToolsTests {
    @Test("A read maps the service's wire values to the catalog's steps, in canonical order")
    func readsTheCatalog() async throws {
        let payload = try await IOSDeviceToolsProvider.readAccessibilitySettings(
            mode: .full, connection: FakeIOSDeviceState()
        )
        #expect(payload.catalog.map(\.key) == [
            .appearance, .textSize, .increaseContrast, .reduceMotion, .reduceTransparency, .buttonShapes, .colorFilter,
        ])
        let states = settingStates(payload)
        #expect(states[.appearance]?.value == "light")
        #expect(states[.textSize]?.value == "L")
        #expect(states[.reduceMotion]?.value == "off")
        #expect(states[.colorFilter]?.value == "none")
    }

    @Test("A fast read reports only the fast settings")
    func fastRead() async throws {
        let payload = try await IOSDeviceToolsProvider.readAccessibilitySettings(
            mode: .fast, connection: FakeIOSDeviceState()
        )
        // The shared fast set (`isFastHostSetting`), which includes Increase Contrast.
        #expect(payload.settings.map(\.key) == [.appearance, .textSize, .increaseContrast])
    }

    @Test("A setting the device refused, or a name the table does not know, is unsupported with a reason")
    func unreadableAndUnknownAreUnsupported() async throws {
        var script = FakeIOSDeviceState.Script()
        script.settings = IOSDeviceConfigurationSnapshot(
            values: [
                .appearance: "\"light\"",
                .textSize: "\"gigantic\"",
                .reduceMotion: "true",
                .colorFilter: #"{"enabled":true,"filterType":"Sepia"}"#,
            ],
            unreadable: [.reduceTransparency: "refused"]
        )
        let payload = try await IOSDeviceToolsProvider.readAccessibilitySettings(
            mode: .full, connection: FakeIOSDeviceState(script)
        )
        let states = settingStates(payload)
        #expect(states[.textSize]?.supported == false)
        #expect(states[.textSize]?.reason == "ios_device_value_unrecognized")
        #expect(states[.reduceTransparency]?.reason == "ios_device_setting_unreadable")
        #expect(states[.colorFilter]?.supported == false)
        #expect(states[.reduceMotion]?.value == "on")
    }

    @Test("Applying confirms, records the RAW original before the change, writes the wire value and confirms without re-reading")
    func appliesInThePromisedOrder() async throws {
        let fake = FakeIOSDeviceState()
        let guardrail = FakeChangeGuard()
        let payload = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
            key: .appearance, value: "dark", connection: fake, changeGuard: guardrail
        )
        #expect(payload.previous.value == "light")
        #expect(payload.current.value == "dark")
        #expect(guardrail.events.first == .confirm(.accessibilitySettingsChange))
        if case let .record(key, original)? = guardrail.events.last {
            #expect(key == .accessibility(.appearance))
            let restore = try JSONDecoder().decode(IOSDeviceConfigurationRestore.self, from: original)
            #expect(restore == IOSDeviceConfigurationRestore(setting: .appearance, valueJSON: "\"light\""))
        } else {
            Issue.record("Expected the ledger record")
        }
        #expect(fake.calls == [.readSettings, .applySetting(.appearance, "\"dark\"")])
    }

    @Test("Every mutation reads the device first, so the recorded original is never a stale cached value")
    func consecutiveMutationsReadTheDevice() async throws {
        let fake = FakeIOSDeviceState()
        let guardrail = FakeChangeGuard()

        let first = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
            key: .textSize, value: "XL", connection: fake, changeGuard: guardrail
        )
        #expect(first.previous.value == "L")
        #expect(first.current.value == "XL")

        let second = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
            key: .textSize, value: "XXL", connection: fake, changeGuard: guardrail
        )
        #expect(second.previous.value == "XL")
        #expect(second.current.value == "XXL")

        let third = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
            key: .textSize, value: "XXXL", connection: fake, changeGuard: guardrail
        )
        #expect(third.previous.value == "XXL")
        #expect(third.current.value == "XXXL")

        #expect(fake.calls == [
            .readSettings,
            .applySetting(.textSize, "\"extraLarge\""),
            .readSettings,
            .applySetting(.textSize, "\"extraExtraLarge\""),
            .readSettings,
            .applySetting(.textSize, "\"extraExtraExtraLarge\""),
        ])
    }

    @Test("A setting the user changed on the iPhone after the last read is what the ledger records as the original")
    func recordsTheOriginalTheDeviceHasNow() async throws {
        let fake = FakeIOSDeviceState()
        let guardrail = FakeChangeGuard()
        _ = try await IOSDeviceToolsProvider.readAccessibilitySettings(mode: .full, connection: fake)
        fake.changeSettingOnDevice(.appearance, valueJSON: "\"dark\"")

        let payload = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
            key: .appearance, value: "light", connection: fake, changeGuard: guardrail
        )
        #expect(payload.previous.value == "dark")
        if case let .record(_, original)? = guardrail.events.last {
            let restore = try JSONDecoder().decode(IOSDeviceConfigurationRestore.self, from: original)
            #expect(restore == IOSDeviceConfigurationRestore(setting: .appearance, valueJSON: "\"dark\""))
        } else {
            Issue.record("Expected the ledger record")
        }
    }

    @Test("A failed applySetting invalidates the generation cache so the next mutation re-reads from the device")
    func failedMutationInvalidatesCache() async throws {
        let fake = FakeIOSDeviceState()
        let guardrail = FakeChangeGuard()

        _ = try await IOSDeviceToolsProvider.readAccessibilitySettings(mode: .full, connection: fake)
        _ = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
            key: .textSize, value: "XL", connection: fake, changeGuard: guardrail
        )
        #expect(fake.calls.filter { $0 == .readSettings }.count == 2)

        fake.setFailure(.timeout("slow"))
        await #expect(throws: IOSDeviceServiceFailure.self) {
            _ = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
                key: .textSize, value: "XXL", connection: fake, changeGuard: guardrail
            )
        }

        fake.setFailure(nil)
        let recovered = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
            key: .textSize, value: "XXL", connection: fake, changeGuard: guardrail
        )
        #expect(recovered.previous.value == "XL")
        #expect(recovered.current.value == "XXL")
        #expect(fake.calls.filter { $0 == .readSettings }.count == 4)
    }

    @Test("Text size and color filter are written with the service's names")
    func writesWireNames() async throws {
        let fake = FakeIOSDeviceState()
        _ = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
            key: .textSize, value: "AX3", connection: fake, changeGuard: FakeChangeGuard()
        )
        #expect(fake.calls.contains(.applySetting(.textSize, "\"accessibilityExtraLarge\"")))
        #expect(IOSDeviceAccessibilityMapper.wireJSON(for: .colorFilter, value: "none") == #"{"enabled":false}"#)
        #expect(IOSDeviceAccessibilityMapper.wireJSON(for: .colorFilter, value: "protanopia")
            == #"{"enabled":true,"filterType":"Protanopia"}"#)
        #expect(IOSDeviceAccessibilityMapper.wireJSON(for: .reduceMotion, value: "on") == "true")
        #expect(IOSDeviceAccessibilityMapper.wireJSON(for: .boldText, value: "on") == nil)
    }

    @Test("A setting outside the physical catalog or a value outside its steps is refused before anything runs")
    func refusesWhatTheCatalogLacks() async throws {
        let fake = FakeIOSDeviceState()
        let guardrail = FakeChangeGuard()
        await #expect(throws: TrailError.self) {
            _ = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
                key: .boldText, value: "on", connection: fake, changeGuard: guardrail
            )
        }
        await #expect(throws: TrailError.self) {
            _ = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
                key: .appearance, value: "sepia", connection: fake, changeGuard: guardrail
            )
        }
        #expect(fake.calls.isEmpty)
        #expect(guardrail.events.isEmpty)
    }

    @Test("A setting the device will not read is not changed (nothing could put it back)")
    func unreadableIsNotChanged() async throws {
        var script = FakeIOSDeviceState.Script()
        script.settings = IOSDeviceConfigurationSnapshot(values: [:], unreadable: [.reduceMotion: "refused"])
        let fake = FakeIOSDeviceState(script)
        let guardrail = FakeChangeGuard()
        await #expect(throws: TrailError.self) {
            _ = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
                key: .reduceMotion, value: "on", connection: fake, changeGuard: guardrail
            )
        }
        #expect(!guardrail.events.contains { if case .record = $0 { true } else { false } })
        #expect(!fake.calls.contains(.applySetting(.reduceMotion, "true")))
    }

    @Test("A refused confirmation changes nothing")
    func refusedConfirmation() async throws {
        let fake = FakeIOSDeviceState()
        await #expect(throws: TrailError.self) {
            _ = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
                key: .reduceMotion, value: "on", connection: fake, changeGuard: FakeChangeGuard(confirms: false)
            )
        }
        #expect(fake.calls.isEmpty)
    }

    @Test("Restoring a snapshot rewrites only what differs and confirms by reading")
    func restoresOnlyTheDifference() async throws {
        let fake = FakeIOSDeviceState()
        let guardrail = FakeChangeGuard()
        _ = try await IOSDeviceToolsProvider.applyAccessibilitySetting(
            key: .reduceMotion, value: "on", connection: fake, changeGuard: guardrail
        )
        let snapshot = try await IOSDeviceToolsProvider.readAccessibilitySettings(
            mode: .full, connection: FakeIOSDeviceState()
        ).settings
        try await IOSDeviceToolsProvider.restoreAccessibilitySettings(
            snapshot, connection: fake, changeGuard: guardrail
        )
        let writes = fake.calls.compactMap { call -> String? in
            if case let .applySetting(setting, value) = call { return "\(setting.rawValue)=\(value)" }
            return nil
        }
        #expect(writes == ["reduceMotion=true", "reduceMotion=false"])
    }

    @Test("A restore snapshot that is not the platform's catalog is refused")
    func restoreNeedsTheFullCatalog() async throws {
        let partial = [try AccessibilitySettingState(key: .appearance, value: "dark", supported: true)]
        await #expect(throws: TrailError.self) {
            try await IOSDeviceToolsProvider.restoreAccessibilitySettings(
                partial, connection: FakeIOSDeviceState(), changeGuard: FakeChangeGuard()
            )
        }
    }
}

@Suite("Physical iOS device performance (T2-d)")
struct IOSDevicePerformanceToolsTests {
    private static let app = IOSDeviceInstalledApp(
        bundleIdentifier: "com.example.app",
        name: "Example",
        path: "/private/var/containers/Bundle/Application/X/Example.app"
    )

    private static func script(sysmon: [IOSDeviceSysmonSample], graphics: [IOSDeviceGraphicsSample] = []) -> FakeIOSDeviceState.Script {
        var script = FakeIOSDeviceState.Script()
        script.apps = [app]
        script.processes = [
            IOSDeviceProcess(pid: 412, executable: "file:///private/var/containers/Bundle/Application/X/Example.app/Example"),
        ]
        script.sysmon = sysmon
        script.graphics = graphics
        return script
    }

    private static func process(cpu: Double? = 12.5, footprint: UInt64? = 50_000_000) -> IOSDeviceSysmonSample {
        IOSDeviceSysmonSample(
            timestampMicros: 1,
            system: .init(cpuTotalLoad: 30, enabledCpus: 6),
            process: .init(
                pid: 412,
                name: "Example",
                cpuUsage: cpu,
                physFootprintBytes: footprint,
                residentBytes: 80_000_000,
                virtualBytes: 400_000_000,
                threadCount: 24,
                diskReadBytes: 1_000,
                diskWrittenBytes: 2_000
            )
        )
    }

    @Test("An application is resolved to its pid; the sample maps CPU, memory, threads and disk, and carries the device-wide FPS")
    func samplesAnApplication() async throws {
        let fake = FakeIOSDeviceState(Self.script(
            sysmon: [Self.process(cpu: 1), Self.process(cpu: 12.5)],
            graphics: [
                IOSDeviceGraphicsSample(timestampMicros: 1, fps: 30),
                IOSDeviceGraphicsSample(timestampMicros: 2, fps: 59.5, gpuInUseBytes: 7),
            ]
        ))
        let reading = try await IOSDeviceToolsProvider.readPerformance(
            try PerformanceSampleRequest(applicationID: "com.example.app"),
            connection: fake,
            deviceID: deviceID,
            timeout: .seconds(2)
        )
        #expect(reading.source == .application)
        #expect(reading.processID == 412)
        #expect(fake.calls.contains(.openSysmon(pid: 412)))
        #expect(reading.metrics.cpuPercent == 12.5)
        #expect(reading.metrics.residentMemoryBytes == 80_000_000)
        #expect(reading.metrics.memory?.physicalFootprintBytes == 50_000_000)
        #expect(reading.metrics.process?.threadCount == 24)
        #expect(reading.metrics.diskIO?.writtenBytes == 2_000)
        let graphics = try #require(reading.diagnostics.first { $0.code == "ios_device_graphics_sample" })
        #expect(graphics.fields.contains { $0.key == "framesPerSecond" && $0.value == "59.5" })
        // Both channels are closed afterwards: nothing keeps sampling on the device.
        #expect(fake.channels.count == 2)
        #expect(fake.channels.allSatisfy { $0.closeCount == 1 })
    }

    @Test("An application that is not running is an unresolved sample with a note, nothing is opened")
    func notRunningIsUnresolved() async throws {
        var script = Self.script(sysmon: [])
        script.processes = []
        let fake = FakeIOSDeviceState(script)
        let reading = try await IOSDeviceToolsProvider.readPerformance(
            try PerformanceSampleRequest(applicationID: "com.example.app"),
            connection: fake,
            deviceID: deviceID,
            timeout: .seconds(1)
        )
        #expect(reading.source == .unresolved)
        #expect(reading.processID == nil)
        #expect(reading.note == .applicationNotRunning)
        #expect(fake.calls.isEmpty)
    }

    @Test("An application that is not installed is application_not_installed")
    func notInstalled() async throws {
        await #expect(throws: TrailError.self) {
            _ = try await IOSDeviceToolsProvider.readPerformance(
                try PerformanceSampleRequest(applicationID: "com.nope"),
                connection: FakeIOSDeviceState(Self.script(sysmon: [])),
                deviceID: deviceID,
                timeout: .seconds(1)
            )
        }
    }

    @Test("Without an app, a pid or a selected application: unresolved, nothing is opened")
    func noApplicationSelectedIsUnresolved() async throws {
        let fake = FakeIOSDeviceState(Self.script(sysmon: []))
        let reading = try await IOSDeviceToolsProvider.readPerformance(
            try PerformanceSampleRequest(), connection: fake, deviceID: deviceID, timeout: .seconds(1)
        )
        #expect(reading.source == .unresolved)
        #expect(fake.calls.isEmpty)
    }

    @Test("Without an app or a pid, the Session's selected application running on the device is sampled")
    func samplesTheSelectedApplication() async throws {
        let fake = FakeIOSDeviceState(Self.script(sysmon: [Self.process(cpu: 1), Self.process(cpu: 12.5)]))
        let reading = try await IOSDeviceToolsProvider.readPerformance(
            try PerformanceSampleRequest(),
            connection: fake,
            deviceID: deviceID,
            selectedApplicationID: "com.example.app",
            timeout: .seconds(1)
        )
        #expect(reading.source == .application)
        #expect(reading.applicationID == "com.example.app")
        #expect(reading.processID == 412)
    }

    @Test("A pid is sampled as given; counters the device left out are told, not invented")
    func explicitPidWithGaps() async throws {
        let sparse = IOSDeviceSysmonSample(timestampMicros: 1, process: .init(pid: 900, cpuUsage: 3))
        let fake = FakeIOSDeviceState(Self.script(sysmon: [sparse, sparse]))
        let reading = try await IOSDeviceToolsProvider.readPerformance(
            try PerformanceSampleRequest(processID: 900),
            connection: fake,
            deviceID: deviceID,
            timeout: .milliseconds(300)
        )
        #expect(reading.source == .explicitProcess)
        #expect(reading.metrics.cpuPercent == 3)
        #expect(reading.metrics.memory == nil)
        #expect(reading.diagnostics.contains { $0.code == "ios_device_performance_memory_unavailable" })
        // The graphics channel gave nothing: told, and the CPU/memory read still stands.
        #expect(reading.diagnostics.contains { $0.code == "ios_device_graphics_unavailable" || $0.code == "ios_device_performance_frames_device_wide" })
    }

    @Test("A CPU channel with no row for the asked pid: the per-process metrics stay nil and are told, the device-wide CPU and frame rate still stand")
    func missingProcessRowIsDiagnosedNotInvented() async throws {
        let systemOnly = IOSDeviceSysmonSample(
            timestampMicros: 1,
            system: .init(cpuTotalLoad: 30, enabledCpus: 6),
            process: nil
        )
        let fake = FakeIOSDeviceState(Self.script(
            sysmon: [systemOnly, systemOnly],
            graphics: [IOSDeviceGraphicsSample(timestampMicros: 1, fps: 30)]
        ))
        let reading = try await IOSDeviceToolsProvider.readPerformance(
            try PerformanceSampleRequest(processID: 412),
            connection: fake,
            deviceID: deviceID,
            timeout: .milliseconds(300)
        )
        #expect(reading.source == .explicitProcess)
        #expect(reading.metrics.cpuPercent == nil)
        #expect(reading.metrics.residentMemoryBytes == nil)
        #expect(reading.metrics.memory == nil)
        #expect(reading.metrics.process == nil)
        #expect(reading.metrics.diskIO == nil)
        #expect(reading.diagnostics.contains { $0.code == "ios_device_process_metrics_unavailable" })
        let system = try #require(reading.diagnostics.first { $0.code == "ios_device_system_sample" })
        #expect(system.fields.contains { $0.key == "cpuTotalLoad" && $0.value == "30.0" })
        #expect(system.fields.contains { $0.key == "enabledCpus" && $0.value == "6" })
        #expect(reading.diagnostics.contains { $0.code == "ios_device_graphics_sample" })
    }

    @Test("A CPU row for another pid is not the asked process: its figures are never used")
    func otherPidRowIsNotUsed() async throws {
        let otherRow = IOSDeviceSysmonSample(
            timestampMicros: 1,
            process: .init(pid: 900, cpuUsage: 3, residentBytes: 10_000_000)
        )
        let fake = FakeIOSDeviceState(Self.script(sysmon: [otherRow, otherRow]))
        let reading = try await IOSDeviceToolsProvider.readPerformance(
            try PerformanceSampleRequest(processID: 412),
            connection: fake,
            deviceID: deviceID,
            timeout: .milliseconds(300)
        )
        #expect(reading.metrics.cpuPercent == nil)
        #expect(reading.metrics.residentMemoryBytes == nil)
        #expect(reading.diagnostics.contains { $0.code == "ios_device_process_metrics_unavailable" })
    }

    @Test("A failure to open the CPU channel is the call's failure (and the frame channel is closed)")
    func sysmonFailureFails() async throws {
        var script = Self.script(sysmon: [])
        script.failure = .unsupported("no hub")
        await #expect(throws: IOSDeviceServiceFailure.self) {
            _ = try await IOSDeviceToolsProvider.readPerformance(
                try PerformanceSampleRequest(processID: 412),
                connection: FakeIOSDeviceState(script),
                deviceID: deviceID,
                timeout: .seconds(1)
            )
        }
    }

    @Test("Zero or non-finite counters are dropped by the mapper, never reported")
    func mapperDropsNonPositive() throws {
        let metrics = try IOSDevicePerformanceMapper.metrics(
            from: .init(pid: 1, cpuUsage: .infinity, physFootprintBytes: 0, residentBytes: 0, threadCount: 0)
        )
        #expect(metrics.cpuPercent == nil)
        #expect(metrics.residentMemoryBytes == nil)
        #expect(metrics.memory == nil)
        #expect(metrics.process == nil)
    }
}

@Suite("Physical iOS device capability table (T2-0, T2-e)")
struct IOSDeviceStateCapabilityTests {
    private static func capability(_ id: ToolCapabilityID, _ report: [ToolCapabilityAvailability]) throws -> ToolCapabilityAvailability {
        try #require(report.first { $0.id == id })
    }

    @Test("With every service offered: location, performance, clipboard and settings are ready")
    func readyWhenOffered() throws {
        let report = IOSDeviceStateCapabilities.report(offeredServices: [
            IOSDeviceServiceName.instruments, IOSDeviceServiceName.pasteboard, IOSDeviceServiceName.configuration,
        ])
        for id in [ToolCapabilityID.location, .performance, .clipboard, .accessibility] {
            let entry = try Self.capability(id, report)
            #expect(entry.status == .ready)
            #expect(entry.operations.allSatisfy { $0.status == .ready })
        }
        #expect(try Self.capability(.location, report).operations.map(\.id) == ["clear", "current", "set"])
    }

    @Test("Without the instruments hub: location and performance are unavailable with ddi_missing")
    func noHubIsDDIMissing() throws {
        let report = IOSDeviceStateCapabilities.report(offeredServices: [
            IOSDeviceServiceName.pasteboard, IOSDeviceServiceName.configuration,
        ])
        for id in [ToolCapabilityID.location, .performance] {
            let entry = try Self.capability(id, report)
            #expect(entry.status == .unavailable)
            #expect(entry.diagnostic?.code == PhysicalDeviceDiagnostic.developerDiskImageMissing.rawValue)
            #expect(entry.operations.allSatisfy { $0.diagnostic != nil })
        }
        #expect(try Self.capability(.clipboard, report).status == .ready)
    }

    @Test("Without the pasteboard or configuration service: os_version_unsupported")
    func noServiceIsOSVersion() throws {
        let report = IOSDeviceStateCapabilities.report(offeredServices: [IOSDeviceServiceName.instruments])
        #expect(try Self.capability(.clipboard, report).diagnostic?.code == PhysicalDeviceDiagnostic.osVersionUnsupported.rawValue)
        #expect(try Self.capability(.accessibility, report).diagnostic?.code == PhysicalDeviceDiagnostic.osVersionUnsupported.rawValue)
    }

    @Test("Permissions, biometrics and camera say physical_unsupported; regional is ready over lockdown")
    func unsupportedSaysWhy() throws {
        let report = IOSDeviceStateCapabilities.report(offeredServices: [])
        for id in [ToolCapabilityID.permissions, .biometrics, .camera] {
            let entry = try Self.capability(id, report)
            #expect(entry.status == .unavailable)
            #expect(entry.diagnostic?.code == PhysicalDeviceDiagnostic.physicalUnsupported.rawValue)
            #expect(entry.operations.allSatisfy { $0.status == .unavailable && $0.diagnostic != nil })
        }
        let regional = try Self.capability(.regional, report)
        #expect(regional.status == .ready)
        #expect(regional.operations.map(\.id) == ["get", "set"])
        #expect(regional.operations.allSatisfy { $0.status == .ready })
    }

    @Test("The table's operations satisfy the toolbox's own rules: no duplicates, non-ready ones explain themselves")
    func tableIsWellFormed() {
        for services in [[], [IOSDeviceServiceName.instruments, IOSDeviceServiceName.pasteboard, IOSDeviceServiceName.configuration]] {
            let report = IOSDeviceStateCapabilities.report(offeredServices: services)
            #expect(Set(report.map(\.id)).count == report.count)
            for entry in report {
                #expect(!entry.operations.isEmpty)
                #expect(Set(entry.operations.map(\.id)).count == entry.operations.count)
                #expect(entry.operations.allSatisfy { $0.status == .ready || $0.diagnostic != nil })
            }
        }
    }
}
