import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android Emulator discovery")
struct AndroidEmulatorDiscoveryTests {
    private let parser = AndroidEmulatorDiscoveryParser()

    @Test("AVD and ADB parsers deduplicate and sort deterministic input")
    func parsersDeduplicateAndSort() throws {
        #expect(
            parser.parseAVDList("Pixel_Z\r\nINFO ignored\r\nPixel_A\r\nPixel_Z\r\n")
                == ["Pixel_A", "Pixel_Z"]
        )

        let devices = try parser.parseADBDevices(
            """
            * daemon started successfully
            List of devices attached
            emulator-5556 offline transport_id:2
            physical-device device product:phone
            emulator-5554 device product:sdk model:Pixel
            emulator-5554 device product:sdk model:Pixel

            """
        )
        #expect(devices == [
            AndroidADBDeviceRecord(serial: "emulator-5554", states: ["device"]),
            AndroidADBDeviceRecord(serial: "emulator-5556", states: ["offline"]),
        ])
    }

    @Test("Malformed ADB output fails instead of looking like an empty fleet")
    func malformedADBOutputFails() {
        #expect(throws: TrailError.self) {
            _ = try parser.parseADBDevices("adb server protocol failure")
        }
    }

    @Test("Stopped, ready, transitioning, and unavailable AVDs merge deterministically")
    func lifecycleStatesMerge() async throws {
        let executor = StubAndroidCommandExecutor(responses: [
            key("emulator", ["-list-avds"]): .output("Pixel_Stopped\nPixel_Ready\n"),
            key("adb", ["devices", "-l"]): .output(
                """
                List of devices attached
                emulator-5558 offline transport_id:3
                emulator-5556 device transport_id:2
                emulator-5554 device transport_id:1
                """
            ),
            key("adb", ["-s", "emulator-5554", "emu", "avd", "name"]): .output("Pixel_Ready\nOK\n"),
            key("adb", ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"]): .output("1\n"),
            key("adb", ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"]): .output("AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE\n"),
            key("adb", ["-s", "emulator-5556", "emu", "avd", "name"]): .output("Pixel_Booting\n"),
            key("adb", ["-s", "emulator-5556", "shell", "getprop", "sys.boot_completed"]): .output("0\n"),
            key("adb", ["-s", "emulator-5558", "emu", "avd", "name"]): .output("Pixel_Offline\n"),
        ])

        let devices = try await discovery(executor: executor).discover(
            observedMonotonicNanoseconds: 42
        )

        #expect(devices.map(\.name) == [
            "Pixel_Booting", "Pixel_Offline", "Pixel_Ready", "Pixel_Stopped",
        ])
        let byName = Dictionary(uniqueKeysWithValues: devices.map { ($0.name, $0) })
        #expect(byName["Pixel_Stopped"]?.observedState == .stopped)
        #expect(byName["Pixel_Stopped"]?.sessionReadiness == .notProbed)
        #expect(byName["Pixel_Booting"]?.observedState == .transitioning)
        #expect(byName["Pixel_Booting"]?.sessionReadiness == .probing)
        #expect(byName["Pixel_Offline"]?.observedState == .unavailable)
        #expect(byName["Pixel_Offline"]?.diagnostic?.code == "android_adb_device_unavailable")

        let ready = try #require(byName["Pixel_Ready"])
        #expect(ready.deviceID.nativeIdentifier == "Pixel_Ready")
        #expect(ready.platform == .android)
        #expect(ready.environment == .emulator)
        #expect(ready.observedState == .started)
        #expect(ready.sessionReadiness == .ready)
        #expect(ready.bootIdentity == "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")
        #expect(ready.observedMonotonicNanoseconds == 42)
    }

    @Test("An AVD missing from adb whose emulator runs is transitioning, not stopped")
    func runningEmulatorBetweenTransports() async throws {
        let executor = StubAndroidCommandExecutor(responses: [
            key("emulator", ["-list-avds"]): .output("Pixel_Rebooting\nPixel_Stopped\n"),
            // A reboot: adb sends an empty list between the old transport and the new one.
            key("adb", ["devices", "-l"]): .output("List of devices attached\n"),
        ])

        let devices = try await discovery(executor: executor, running: ["Pixel_Rebooting"])
            .discover(observedMonotonicNanoseconds: 1)

        let byName = Dictionary(uniqueKeysWithValues: devices.map { ($0.name, $0) })
        #expect(byName["Pixel_Rebooting"]?.observedState == .transitioning)
        #expect(byName["Pixel_Rebooting"]?.sessionReadiness == .probing)
        #expect(byName["Pixel_Stopped"]?.observedState == .stopped)
    }

    @Test("An offline emulator whose process runs is booting: transitioning, with the adb evidence")
    func offlineRunningEmulatorIsBooting() async throws {
        let executor = StubAndroidCommandExecutor(responses: [
            key("emulator", ["-list-avds"]): .output("Pixel_Booting\n"),
            key("adb", ["devices", "-l"]): .output("List of devices attached\nemulator-5554 offline transport_id:9\n"),
            key("adb", ["-s", "emulator-5554", "emu", "avd", "name"]): .output("Pixel_Booting\nOK\n"),
        ])

        let booting = try await discovery(executor: executor, running: ["Pixel_Booting"])
            .discover(observedMonotonicNanoseconds: 1)
        #expect(booting.first?.observedState == .transitioning)
        #expect(booting.first?.sessionReadiness == .probing)
        #expect(booting.first?.diagnostic?.code == "android_adb_device_unavailable")

        let hung = try await discovery(executor: executor).discover(observedMonotonicNanoseconds: 1)
        #expect(hung.first?.observedState == .unavailable)
    }

    @Test("The emulator lock names its process id")
    func lockProcessID() {
        #expect(AndroidAVDProcessLiveness.processID(inLock: Data("70595\0".utf8)) == 70595)
        #expect(AndroidAVDProcessLiveness.processID(inLock: Data("123\n".utf8)) == 123)
        #expect(AndroidAVDProcessLiveness.processID(inLock: Data()) == nil)
        #expect(AndroidAVDProcessLiveness.processID(inLock: Data("abc".utf8)) == nil)
        #expect(AndroidAVDProcessLiveness.processID(inLock: Data("0".utf8)) == nil)
    }

    @Test("Missing system boot property falls back to the emulator boot property")
    func legacyBootPropertyCompletesDiscovery() async throws {
        let executor = StubAndroidCommandExecutor(responses: [
            key("emulator", ["-list-avds"]): .output("Pixel\n"),
            key("adb", ["devices", "-l"]): .output(
                "List of devices attached\nemulator-5554 device\n"
            ),
            key("adb", ["-s", "emulator-5554", "emu", "avd", "name"]): .output("Pixel\n"),
            key("adb", ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"]): .output("\n"),
            key("adb", ["-s", "emulator-5554", "shell", "getprop", "dev.bootcomplete"]): .output("1\n"),
            key("adb", ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"]): .output("AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE\n"),
        ])

        let device = try #require(
            try await discovery(executor: executor).discover(
                observedMonotonicNanoseconds: 43
            ).first
        )

        #expect(device.observedState == .started)
        #expect(device.sessionReadiness == .ready)
        #expect(device.bootIdentity == "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")
    }

    @Test("Duplicate AVD identity fails closed with sorted conflict evidence")
    func duplicateAVDIdentityFailsClosed() async throws {
        let executor = StubAndroidCommandExecutor(responses: [
            key("emulator", ["-list-avds"]): .output("Pixel\n"),
            key("adb", ["devices", "-l"]): .output(
                """
                List of devices attached
                emulator-5556 device transport_id:2
                emulator-5554 device transport_id:1
                """
            ),
            key("adb", ["-s", "emulator-5554", "emu", "avd", "name"]): .output("Pixel\n"),
            key("adb", ["-s", "emulator-5556", "emu", "avd", "name"]): .output("Pixel\n"),
            key("adb", ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"]): .output("0\n"),
            key("adb", ["-s", "emulator-5556", "shell", "getprop", "sys.boot_completed"]): .output("0\n"),
        ])

        let devices = try await discovery(executor: executor).discover(
            observedMonotonicNanoseconds: 7
        )

        let device = try #require(devices.first)
        #expect(devices.count == 1)
        #expect(device.observedState == .unavailable)
        #expect(device.diagnostic?.code == "android_avd_identity_conflict")
        #expect(device.diagnostic?.fields.last?.value == "emulator-5554,emulator-5556")
    }

    @Test("A failed per-device probe remains diagnostic without hiding healthy devices")
    func partialProbeFailureIsIsolated() async throws {
        let executor = StubAndroidCommandExecutor(responses: [
            key("emulator", ["-list-avds"]): .output("Healthy\nBroken\n"),
            key("adb", ["devices", "-l"]): .output(
                """
                List of devices attached
                emulator-5554 device
                emulator-5556 device
                """
            ),
            key("adb", ["-s", "emulator-5554", "emu", "avd", "name"]): .output("Healthy\n"),
            key("adb", ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"]): .output("1\n"),
            key("adb", ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"]): .output("12345678-1234-4234-8234-123456789abc\n"),
            key("adb", ["-s", "emulator-5556", "emu", "avd", "name"]): .output("Broken\n"),
            key("adb", ["-s", "emulator-5556", "shell", "getprop", "sys.boot_completed"]): .failure,
        ])

        let devices = try await discovery(executor: executor).discover(
            observedMonotonicNanoseconds: 9
        )
        let byName = Dictionary(uniqueKeysWithValues: devices.map { ($0.name, $0) })

        #expect(byName["Healthy"]?.sessionReadiness == .ready)
        #expect(byName["Broken"]?.observedState == .transitioning)
        #expect(byName["Broken"]?.sessionReadiness == .failed)
        #expect(byName["Broken"]?.diagnostic?.code == "android_boot_readiness_unavailable")
    }

    @Test("Either fleet command failure throws a typed discovery error", arguments: [
        "emulator", "adb",
    ])
    func fleetCommandFailureThrows(failingExecutable: String) async {
        let executor = StubAndroidCommandExecutor(responses: [
            key("emulator", ["-list-avds"]): failingExecutable == "emulator" ? .failure : .output("Pixel\n"),
            key("adb", ["devices", "-l"]): failingExecutable == "adb" ? .failure : .output("List of devices attached\n"),
        ])

        do {
            _ = try await discovery(executor: executor).discover(
                observedMonotonicNanoseconds: 1
            )
            Issue.record("Expected discovery to fail")
        } catch let error as TrailError {
            #expect(error.code == .hostTransportUnavailable)
            #expect(error.retryable)
            #expect(error.details.first?.key == "source")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("An AVD whose folder is gone is not a device, unless an instance of it runs")
    func orphanAVDIsDropped() async throws {
        let executor = StubAndroidCommandExecutor(responses: [
            key("emulator", ["-list-avds"]): .output("Healthy\nOrphan\nRunningOrphan\n"),
            key("adb", ["devices", "-l"]): .output(
                "List of devices attached\nemulator-5554 offline\n"
            ),
            key("adb", ["-s", "emulator-5554", "emu", "avd", "name"]): .output("RunningOrphan\nOK\n"),
        ])

        let devices = try await discovery(
            executor: executor,
            orphans: ["Orphan", "RunningOrphan"]
        ).discover(observedMonotonicNanoseconds: 3)
        let names = Set(devices.map(\.name))

        #expect(names == ["Healthy", "RunningOrphan"])
    }

    @Test("AVD installation reads the ini path and falls back to the .avd folder")
    func avdInstallationCheck() {
        let directory = URL(fileURLWithPath: "/avd", isDirectory: true)
        let iniFor: (URL) -> String? = { url in
            url.lastPathComponent == "Moved.ini" ? "avd.ini.encoding=UTF-8\npath=/elsewhere/Moved.avd\n" : nil
        }
        #expect(
            AndroidAVDInstallation.isInstalled(
                avdName: "Moved", in: directory,
                fileExists: { $0 == "/elsewhere/Moved.avd/config.ini" }, readINI: iniFor
            )
        )
        #expect(
            AndroidAVDInstallation.isInstalled(
                avdName: "Plain", in: directory,
                fileExists: { $0 == "/avd/Plain.avd/config.ini" }, readINI: iniFor
            )
        )
        #expect(
            !AndroidAVDInstallation.isInstalled(
                avdName: "Gone", in: directory, fileExists: { _ in false }, readINI: iniFor
            )
        )
    }

    private func discovery(
        executor: StubAndroidCommandExecutor,
        running: Set<String> = [],
        orphans: Set<String> = []
    ) -> AndroidEmulatorDiscovery {
        AndroidEmulatorDiscovery(
            tools: Self.tools,
            executor: executor,
            emulatorProcessAlive: { avdName, _ in running.contains(avdName) },
            avdIsInstalled: { avdName, _ in !orphans.contains(avdName) }
        )
    }

    private static let tools = AndroidHostToolResolution(
        adb: AndroidResolvedHostTool(
            tool: .adb,
            executablePath: "adb",
            source: .explicitOverride,
            searchAttempts: []
        ),
        emulator: AndroidResolvedHostTool(
            tool: .emulator,
            executablePath: "emulator",
            source: .explicitOverride,
            searchAttempts: []
        )
    )
}

private enum StubResponse: Sendable {
    case output(String)
    case failure
}

private actor StubAndroidCommandExecutor: AndroidCommandExecuting {
    private let responses: [String: StubResponse]

    init(responses: [String: StubResponse]) {
        self.responses = responses
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidCommandResult {
        guard let response = responses[key(command.executable, command.arguments)] else {
            throw TrailError(
                code: .internal,
                message: "Unexpected test command.",
                details: [.init(key: "command", value: command.arguments.joined(separator: " "))]
            )
        }
        switch response {
        case .output(let output):
            return AndroidCommandResult(
                termination: .exited(0),
                standardOutput: output,
                standardError: ""
            )
        case .failure:
            throw TrailError(code: .hostTransportUnavailable, message: "fixture failure")
        }
    }
}

private func key(_ executable: String, _ arguments: [String]) -> String {
    ([executable] + arguments).joined(separator: "\u{1f}")
}
