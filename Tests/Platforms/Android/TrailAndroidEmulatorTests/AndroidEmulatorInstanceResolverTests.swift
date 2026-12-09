import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android Emulator running-instance resolver")
struct AndroidEmulatorInstanceResolverTests {
    private static let adb = "/sdk/platform-tools/adb"
    private static let bootIdentity = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"

    @Test("Stable AVD identity resolves one ready live serial with its boot identity")
    func resolvesExactLiveInstance() async throws {
        let executor = InstanceResolverCommandExecutor(responses: Self.readyResponses)

        let instance = try await resolver(executor).resolve(
            deviceID(),
            expectedBootIdentity: Self.bootIdentity.uppercased()
        )
        let expectedDeviceID = try deviceID()

        #expect(instance.deviceID == expectedDeviceID)
        #expect(instance.serial == "emulator-5554")
        #expect(instance.bootIdentity == Self.bootIdentity)
        #expect(await executor.arguments() == [
            ["devices", "-l"],
            ["-s", "emulator-5554", "emu", "avd", "name"],
            ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"],
            ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"],
        ])
    }

    @Test("Missing system boot property falls back to the emulator boot property")
    func legacyBootPropertyResolvesLiveInstance() async throws {
        var responses = Self.readyResponses
        responses[key([
            "-s", "emulator-5554", "shell", "getprop", "sys.boot_completed",
        ])] = .output("\n")
        responses[key([
            "-s", "emulator-5554", "shell", "getprop", "dev.bootcomplete",
        ])] = .output("1\n")
        let executor = InstanceResolverCommandExecutor(responses: responses)

        let instance = try await resolver(executor).resolve(deviceID())

        #expect(instance.serial == "emulator-5554")
        #expect(instance.bootIdentity == Self.bootIdentity)
        #expect(await executor.arguments() == [
            ["devices", "-l"],
            ["-s", "emulator-5554", "emu", "avd", "name"],
            ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"],
            ["-s", "emulator-5554", "shell", "getprop", "dev.bootcomplete"],
            ["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"],
        ])
    }

    @Test("Missing live AVD mapping is device_not_found")
    func missingInstanceFails() async {
        let executor = InstanceResolverCommandExecutor(responses: [
            key(["devices", "-l"]): .output(
                "List of devices attached\nemulator-5554 device\n"
            ),
            key(["-s", "emulator-5554", "emu", "avd", "name"]): .output("Other_AVD\n"),
        ])

        await expectError(.deviceNotFound) {
            _ = try await resolver(executor).resolve(deviceID())
        }
    }

    @Test("Two live serials for the same AVD are device_ambiguous")
    func duplicateInstanceFailsClosed() async {
        let executor = InstanceResolverCommandExecutor(responses: [
            key(["devices", "-l"]): .output(
                "List of devices attached\nemulator-5556 device\nemulator-5554 device\n"
            ),
            key(["-s", "emulator-5554", "emu", "avd", "name"]): .output("Pixel_API_36\n"),
            key(["-s", "emulator-5556", "emu", "avd", "name"]): .output("Pixel_API_36\n"),
        ])

        do {
            _ = try await resolver(executor).resolve(deviceID())
            Issue.record("Expected ambiguous running instances")
        } catch let error as TrailError {
            #expect(error.code == .deviceAmbiguous)
            #expect(error.details.last?.value == "emulator-5554,emulator-5556")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Changed kernel boot identity rejects a stale expected fence")
    func staleBootFenceFails() async {
        let executor = InstanceResolverCommandExecutor(responses: Self.readyResponses)

        await expectError(.deviceChanged) {
            _ = try await resolver(executor).resolve(
                deviceID(),
                expectedBootIdentity: "11111111-2222-4333-8444-555555555555"
            )
        }
    }

    @Test(
        "Unavailable ADB state, incomplete boot, and invalid boot identity are device_not_ready",
        arguments: NotReadyFixture.allCases
    )
    private func notReadyFails(fixture: NotReadyFixture) async {
        let executor = InstanceResolverCommandExecutor(responses: fixture.responses)

        await expectError(.deviceNotReady) {
            _ = try await resolver(executor).resolve(deviceID())
        }
    }

    @Test("ADB command failure is host_transport_unavailable")
    func commandFailureIsTyped() async {
        let executor = InstanceResolverCommandExecutor(responses: [
            key(["devices", "-l"]): .failure,
        ])

        await expectError(.hostTransportUnavailable) {
            _ = try await resolver(executor).resolve(deviceID())
        }
    }

    private func resolver(
        _ executor: InstanceResolverCommandExecutor
    ) -> AndroidEmulatorInstanceResolver {
        AndroidEmulatorInstanceResolver(
            adbPath: Self.adb,
            executor: executor,
            commandTimeoutNanoseconds: 123
        )
    }

    private func deviceID() throws -> DeviceID {
        try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36")
    }

    private func expectError(
        _ expectedCode: TrailErrorCode,
        operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            Issue.record("Expected \(expectedCode.rawValue)")
        } catch let error as TrailError {
            #expect(error.code == expectedCode)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    private static let readyResponses: [String: InstanceResolverResponse] = [
        key(["devices", "-l"]): .output(
            "List of devices attached\nemulator-5554 device transport_id:1\n"
        ),
        key(["-s", "emulator-5554", "emu", "avd", "name"]): .output("Pixel_API_36\nOK\n"),
        key(["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"]): .output("1\n"),
        key(["-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id"]): .output("\(bootIdentity.uppercased())\n"),
    ]
}

private enum NotReadyFixture: CaseIterable, Sendable {
    case offline
    case booting
    case missingBootIdentity

    var responses: [String: InstanceResolverResponse] {
        var responses: [String: InstanceResolverResponse] = [
            key(["devices", "-l"]): .output(
                "List of devices attached\nemulator-5554 \(self == .offline ? "offline" : "device")\n"
            ),
            key(["-s", "emulator-5554", "emu", "avd", "name"]): .output("Pixel_API_36\n"),
        ]
        guard self != .offline else { return responses }
        responses[key(["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"])] =
            .output(self == .booting ? "0\n" : "1\n")
        if self == .missingBootIdentity {
            responses[key([
                "-s", "emulator-5554", "shell", "cat", "/proc/sys/kernel/random/boot_id",
            ])] = .output("not-a-boot-id\n")
        }
        return responses
    }
}

private enum InstanceResolverResponse: Sendable {
    case output(String)
    case failure
}

private actor InstanceResolverCommandExecutor: AndroidCommandExecuting {
    private let responses: [String: InstanceResolverResponse]
    private var observedCommands: [AndroidCommand] = []

    init(responses: [String: InstanceResolverResponse]) {
        self.responses = responses
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidCommandResult {
        observedCommands.append(command)
        guard command.executable == "/sdk/platform-tools/adb",
              timeoutNanoseconds == 123,
              let response = responses[key(command.arguments)]
        else {
            throw TrailError(code: .internal, message: "Unexpected instance resolver command.")
        }
        switch response {
        case .output(let output):
            return AndroidCommandResult(
                termination: .exited(0),
                standardOutput: output,
                standardError: ""
            )
        case .failure:
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Fixture command failure.",
                retryable: true
            )
        }
    }

    func arguments() -> [[String]] {
        observedCommands.map(\.arguments)
    }
}

private func key(_ arguments: [String]) -> String {
    arguments.joined(separator: "\u{1f}")
}
