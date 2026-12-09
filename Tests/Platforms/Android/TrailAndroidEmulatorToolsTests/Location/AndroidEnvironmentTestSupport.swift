import Testing
import TrailAndroidEmulator
import TrailAndroidShared
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

actor AndroidEnvironmentCommandExecutor: AndroidCommandExecuting {
    private let avdName: String
    private let serial: String
    private var bootIdentityOutputs: [String]
    private var dumpsysOutputs: [String]
    private var fingerprintOutputs: [String]
    private let failingArgumentSuffixes: [[String]]
    private let shellOutputs: [String: String]
    private var commands: [AndroidCommand] = []

    init(
        avdName: String = "Pixel_9_API_36",
        serial: String = "emulator-5554",
        bootIdentity: String = "123e4567-e89b-42d3-a456-426614174000",
        verificationBootIdentities: [String]? = nil,
        dumpsysOutputs: [String] = [],
        fingerprintOutputs: [String] = [],
        failingArgumentSuffixes: [[String]] = [],
        shellOutputs: [String: String] = [:],
    ) {
        self.avdName = avdName
        self.serial = serial
        bootIdentityOutputs = verificationBootIdentities ?? [bootIdentity]
        self.dumpsysOutputs = dumpsysOutputs
        self.fingerprintOutputs = fingerprintOutputs
        self.failingArgumentSuffixes = failingArgumentSuffixes
        self.shellOutputs = shellOutputs
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidCommandResult {
        // `am get-current-user` is answered here and not recorded: tests read the commands that act.
        if command.arguments.suffix(2) == ["am", "get-current-user"] {
            return success("0\n")
        }
        commands.append(command)
        let arguments = command.arguments

        if arguments == ["devices", "-l"] {
            return success("List of devices attached\n\(serial)\tdevice product:sdk model:Android_SDK transport_id:1\n")
        }
        if arguments == ["-s", serial, "emu", "avd", "name"] {
            return success("\(avdName)\nOK\n")
        }
        if arguments == ["-s", serial, "shell", "getprop", "sys.boot_completed"] {
            return success("1\n")
        }
        if arguments == [
            "-s", serial, "shell", "cat", "/proc/sys/kernel/random/boot_id",
        ] {
            let bootIdentity: String = if bootIdentityOutputs.count > 1 {
                bootIdentityOutputs.removeFirst()
            } else {
                bootIdentityOutputs.first
                    ?? "123e4567-e89b-42d3-a456-426614174000"
            }
            return success("\(bootIdentity)\n")
        }
        if failingArgumentSuffixes.contains(where: { arguments.hasSuffix($0) }) {
            return AndroidCommandResult(
                termination: .exited(1),
                standardOutput: "",
                standardError: "test command failure",
            )
        }
        if arguments == ["-s", serial, "shell", "dumpsys", "fingerprint"] {
            let output: String = if fingerprintOutputs.count > 1 {
                fingerprintOutputs.removeFirst()
            } else {
                fingerprintOutputs.first ?? ""
            }
            return success(output)
        }
        if arguments.count == 6,
           Array(arguments[0 ... 2]) == ["-s", serial, "shell"],
           arguments[3] == "dumpsys",
           arguments[4] == "package"
        {
            let output: String = if dumpsysOutputs.count > 1 {
                dumpsysOutputs.removeFirst()
            } else {
                dumpsysOutputs.first ?? ""
            }
            return success(output)
        }
        if arguments.count == 4, Array(arguments[0 ... 2]) == ["-s", serial, "shell"],
           let output = shellOutputs[arguments[3]]
        {
            return success(output)
        }
        return success("")
    }

    func recordedArguments() -> [[String]] { commands.map(\.arguments) }

    private func success(_ output: String) -> AndroidCommandResult {
        AndroidCommandResult(
            termination: .exited(0),
            standardOutput: output,
            standardError: "",
        )
    }
}

/// Opens an `AndroidEnvironmentSessionFixture` for `body` and closes it on every exit path.
func withAndroidEnvironmentSessionFixture(
    avdName: String = "Pixel_9_API_36",
    _ body: (AndroidEnvironmentSessionFixture) async throws -> Void,
) async throws {
    let fixture = try await AndroidEnvironmentSessionFixture.make(avdName: avdName)
    try await closingOnExit(fixture.close) { try await body(fixture) }
}

/// Created only through `withAndroidEnvironmentSessionFixture`, which guarantees the close.
struct AndroidEnvironmentSessionFixture {
    let runtime: RuntimeCoordinator
    let handle: SessionHandle

    var context: ToolSessionContext { ToolSessionContext(access: handle.access) }

    fileprivate static func make(avdName: String = "Pixel_9_API_36") async throws -> Self {
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: avdName,
        )
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .android,
            environment: .emulator,
            name: "Pixel 9",
            runtime: "Android 16",
            observedState: .started,
            bootIdentity: "123e4567-e89b-42d3-a456-426614174000",
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: 1,
        )
        let adapter = FakeSessionAdapter(
            adapterID: "android-environment-tests",
            namespace: .androidEmulator,
            devices: [device],
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-environment-tests",
            adapters: [adapter],
        )
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "android-environment-tests",
            operation: "tools.environment",
            correlationID: "android-environment-tests",
        )
        let handle = try await runtime.openSession(deviceID: deviceID, owner: owner)
        return Self(runtime: runtime, handle: handle)
    }

    func close() async {
        await handle.close()
        _ = await runtime.shutdown()
    }
}

func androidEnvironmentHostTools() -> AndroidHostToolResolution {
    AndroidHostToolResolution(
        adb: AndroidResolvedHostTool(
            tool: .adb,
            executablePath: "/test/adb",
            source: .explicitOverride,
            searchAttempts: [],
        ),
        emulator: AndroidResolvedHostTool(
            tool: .emulator,
            executablePath: "/test/emulator",
            source: .explicitOverride,
            searchAttempts: [],
        ),
    )
}

private extension Array where Element: Equatable {
    func hasSuffix(_ suffix: [Element]) -> Bool {
        count >= suffix.count && Array(self[(count - suffix.count)...]) == suffix
    }
}
