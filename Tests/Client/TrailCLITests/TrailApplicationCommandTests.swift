import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI Runtime Application")
struct TrailApplicationCommandTests {
    @Test("app list uses shared device precedence and emits selected app")
    func listJSON() async throws {
        let capture = ApplicationOutputCapture()
        let calls = ApplicationCallRecorder()
        let environment = makeApplicationEnvironment(capture: capture, calls: calls)

        try await TrailCommand.execute(
            arguments: ["app", "list", "--device", "ios-simulator:explicit", "--json"],
            environment: environment
        )

        #expect(calls.values == ["list:ios-simulator:explicit"])
        let envelope = try #require(
            JSONSerialization.jsonObject(with: Data(capture.output.utf8)) as? [String: Any]
        )
        #expect(envelope["command"] as? String == "app.list")
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["selectedApplicationId"] as? String == "com.example.Sample")
    }

    @Test("app launch forwards selected fallback, relaunch and repeated arguments")
    func launchOptions() async throws {
        let capture = ApplicationOutputCapture()
        let calls = ApplicationCallRecorder()

        try await TrailCommand.execute(
            arguments: [
                "app", "launch", "--relaunch", "--arg", "--uitest", "--arg", "value",
                "--device", "ios-simulator:explicit",
            ],
            environment: makeApplicationEnvironment(capture: capture, calls: calls)
        )

        #expect(calls.values == [
            "launch:ios-simulator:explicit:<selected>:true:--uitest,value",
        ])
        #expect(capture.output == "launch completed com.example.Sample\n")
    }

    @Test("app clear-data carries --confirm to the daemon as the person's yes, and defaults to none")
    func clearDataConfirmation() async throws {
        for confirm in [false, true] {
            let calls = ApplicationCallRecorder()

            try await TrailCommand.execute(
                arguments: ["app", "clear-data", "com.example.Sample", "--device", "ios-simulator:explicit"]
                    + (confirm ? ["--confirm"] : []),
                environment: makeApplicationEnvironment(capture: ApplicationOutputCapture(), calls: calls)
            )

            #expect(calls.values == ["clear-data:com.example.Sample:\(confirm)"])
        }
    }

    @Test("app install --launch installs, then launches the installed application and prints both")
    func installLaunch() async throws {
        let capture = ApplicationOutputCapture()
        let calls = ApplicationCallRecorder()

        try await TrailCommand.execute(
            arguments: ["app", "install", "/tmp/Sample.app", "--launch", "--json", "--device", "ios-simulator:explicit"],
            environment: makeApplicationEnvironment(capture: capture, calls: calls, installedApplicationID: "com.example.Installed")
        )

        #expect(calls.values == ["launch:ios-simulator:explicit:com.example.Installed:false:"])
        let envelope = try #require(
            JSONSerialization.jsonObject(with: Data(capture.output.utf8)) as? [String: Any]
        )
        let data = try #require(envelope["data"] as? [String: Any])
        // Brief: the launch that came back, which names the application (as MCP).
        #expect(data["operation"] as? String == "launch")
        #expect(data["app"] as? String == "com.example.Installed")
        #expect(data["completed"] as? Bool == true)
        #expect(data["install"] == nil)
    }

    @Test("app commands no longer take --detail")
    func detailIsRejected() async {
        let capture = ApplicationOutputCapture()
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["app", "launch", "--detail", "full", "--device", "ios-simulator:explicit"],
                environment: makeApplicationEnvironment(capture: capture, calls: ApplicationCallRecorder())
            )
        }
    }

    @Test("app launch --json answers the ApplicationBrief by default")
    func launchBriefJSON() async throws {
        let capture = ApplicationOutputCapture()
        try await TrailCommand.execute(
            arguments: ["app", "launch", "--json", "--device", "ios-simulator:explicit"],
            environment: makeApplicationEnvironment(capture: capture, calls: ApplicationCallRecorder())
        )
        let envelope = try #require(
            JSONSerialization.jsonObject(with: Data(capture.output.utf8)) as? [String: Any]
        )
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(Set(data.keys) == ["operation", "app", "completed"])
    }

    @Test("app install --launch prints one line per receipt")
    func installLaunchHuman() async throws {
        let capture = ApplicationOutputCapture()

        try await TrailCommand.execute(
            arguments: ["app", "install", "/tmp/Sample.app", "--launch", "--device", "ios-simulator:explicit"],
            environment: makeApplicationEnvironment(
                capture: capture,
                calls: ApplicationCallRecorder(),
                installedApplicationID: "com.example.Installed"
            )
        )

        #expect(capture.output == "launch completed com.example.Installed\n")
    }

    @Test("app install without --launch does not launch")
    func installOnly() async throws {
        let capture = ApplicationOutputCapture()
        let calls = ApplicationCallRecorder()

        try await TrailCommand.execute(
            arguments: ["app", "install", "/tmp/Sample.app", "--device", "ios-simulator:explicit"],
            environment: makeApplicationEnvironment(capture: capture, calls: calls, installedApplicationID: "com.example.Installed")
        )

        #expect(calls.values.isEmpty)
    }

    @Test("a failure the client has guidance for prints it, in CLI commands, after the error")
    func failurePrintsSharedGuidance() async throws {
        let capture = ApplicationOutputCapture()
        let environment = makeApplicationEnvironment(
            capture: capture,
            calls: ApplicationCallRecorder(),
            installError: TrailClientError(code: .deviceAmbiguous, message: "raw daemon text")
        )

        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["app", "install", "/tmp/Sample.app"],
                environment: environment
            )
        }

        #expect(capture.errorOutput.contains("error [device_ambiguous]: raw daemon text"))
        #expect(capture.errorOutput.contains("next: More than one device is running"))
        #expect(capture.errorOutput.contains("trail devices list"))
        #expect(capture.errorOutput.contains("--device"))
        #expect(!capture.errorOutput.contains("list_devices"))
    }

    @Test("a failure without guidance prints no next line")
    func failureWithoutGuidance() async throws {
        let capture = ApplicationOutputCapture()
        let environment = makeApplicationEnvironment(
            capture: capture,
            calls: ApplicationCallRecorder(),
            installError: TrailClientError(code: .internal, message: "boom")
        )

        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["app", "install", "/tmp/Sample.app", "--device", "ios-simulator:explicit"],
                environment: environment
            )
        }

        #expect(capture.errorOutput.contains("error [internal]: boom"))
        #expect(!capture.errorOutput.contains("next:"))
    }

    @Test("a failure prints its detail evidence as compact lines and never the sensitive keys")
    func failurePrintsDetails() async throws {
        let capture = ApplicationOutputCapture()
        let environment = makeApplicationEnvironment(
            capture: capture,
            calls: ApplicationCallRecorder(),
            installError: TrailClientError(
                code: .internal,
                message: "boom",
                details: [
                    .init(key: "cause", value: "runner died"),
                    .init(key: "swipes", value: "3"),
                    .init(key: "selector", value: "Password123"),
                    .init(key: "remediation", value: "run doctor"),
                ]
            )
        )

        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["app", "install", "/tmp/Sample.app", "--device", "ios-simulator:explicit"],
                environment: environment
            )
        }

        #expect(capture.errorOutput.contains("\n  cause: runner died\n"))
        #expect(capture.errorOutput.contains("\n  swipes: 3\n"))
        #expect(!capture.errorOutput.contains("Password123"))
        #expect(!capture.errorOutput.contains("  remediation:"))
        #expect(capture.errorOutput.contains("remediation: run doctor"))
    }

    @Test("app help uses platform-neutral artifact and identifier language")
    func platformNeutralHelp() {
        let installHelp = ApplicationInstallCommand.helpMessage()
        let launchHelp = ApplicationLaunchCommand.helpMessage()

        // One artifact argument for every platform; help may wrap, so check the parts.
        #expect(installHelp.contains("local application artifact"))
        for artifact in [".app", ".ipa", ".apk"] {
            #expect(installHelp.contains(artifact))
        }
        #expect(launchHelp.contains("Application identifier."))
        #expect(!launchHelp.contains("bundle identifier"))
    }
}

private func makeApplicationEnvironment(
    capture: ApplicationOutputCapture,
    calls: ApplicationCallRecorder,
    installError: TrailClientError? = nil,
    installedApplicationID: String? = nil
) -> TrailCommandEnvironment {
    let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "corr-app-cli")
    let device = DeviceDescriptor(
        deviceID: "ios-simulator:explicit",
        reference: "ios-simulator:explicit",
        platform: .ios,
        environment: .simulator,
        name: "iPhone",
        runtime: "iOS 27.2",
        observedState: .started,
        bootIdentity: "boot-app-cli",
        sessionReadiness: .ready,
        diagnostic: nil,
        observedMonotonicNanoseconds: 1
    )
    let receipt: @Sendable (ApplicationOperation, String?) -> ApplicationOperationReceipt = {
        operation, applicationID in
        ApplicationOperationReceipt(
            operation: operation,
            deviceID: device.deviceID,
            applicationID: applicationID,
            selectedApplicationID: "com.example.Sample",
            sessionID: "session-app-cli",
            generation: 1,
            sequence: 1,
            metadata: metadata
        )
    }
    return TrailCommandEnvironment(
        daemonStatus: { .stopped },
        ensureDaemon: { throw applicationTestError },
        shutdownDaemon: { throw applicationTestError },
        devices: { DeviceList(devices: [device], diagnostics: [], metadata: metadata) },
        sessions: { throw applicationTestError },
        probeSession: { _ in throw applicationTestError },
        applications: TrailCommandApplicationEnvironment(
            list: { deviceID in
                calls.append("list:\(deviceID)")
                return ApplicationList(
                    applications: [InstalledApplication(
                        applicationID: "com.example.Sample",
                        name: "Sample",
                        isSystem: false
                    )],
                    selectedApplicationID: "com.example.Sample",
                    metadata: metadata
                )
            },
            select: { _, id in receipt(.select, id) },
            install: { _, _ in
                if let installError { throw installError }
                return receipt(.install, installedApplicationID)
            },
            uninstall: { _, id in receipt(.uninstall, id) },
            launch: { deviceID, id, options in
                calls.append("launch:\(deviceID):\(id ?? "<selected>"):\(options.relaunch):\(options.arguments.joined(separator: ","))")
                return receipt(.launch, id)
            },
            activate: { _, id in receipt(.activate, id) },
            terminate: { _, id in receipt(.terminate, id) },
            reset: { _, id in receipt(.reset, id) },
            openURL: { _, _ in receipt(.openURL, nil) },
            clearData: { _, id in
                calls.append("clear-data:\(id ?? "<selected>"):\(TrailCallConfirmation.isConfirmed)")
                return receipt(.clearData, id)
            }
        ),
        openSessionHold: { _ in throw applicationTestError },
        waitForInterrupt: {},
        writeStandardOutput: { capture.append($0) },
        writeStandardError: { capture.appendError($0) }
    )
}

private let applicationTestError = TrailClientError(
    code: .internal,
    message: "Unexpected operation in Application CLI test."
)

private final class ApplicationOutputCapture: Sendable {
    private let value = Mutex("")
    var output: String { value.withLock { $0 } }
    func append(_ text: String) { value.withLock { $0 += text } }
    private let errorValue = Mutex("")
    var errorOutput: String { errorValue.withLock { $0 } }
    func appendError(_ text: String) { errorValue.withLock { $0 += text } }
}

private final class ApplicationCallRecorder: Sendable {
    private let value = Mutex<[String]>([])
    var values: [String] { value.withLock { $0 } }
    func append(_ text: String) { value.withLock { $0.append(text) } }
}
