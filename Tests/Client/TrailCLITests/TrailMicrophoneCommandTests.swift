import ArgumentParser
import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI microphone")
struct TrailMicrophoneCommandTests {
    @Test("set forwards the observed app and returns the native microphone state")
    func host() async throws {
        let backend = MicrophoneBackend()
        try await TrailCommand.execute(
            arguments: [
                "microphone", "set", "host", "--device", "ios:one", "--app", "com.example.app",
                "--json",
            ],
            environment: backend.environment
        )

        #expect(backend.selections.withLock { $0 } == [
            MicrophoneSelection(source: "host", applicationID: "com.example.app")
        ])
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(backend.output.withLock { $0 }.utf8))
        #expect(envelope.command == "microphone.set")
        #expect(envelope.data == MicrophoneBackend.state("ios:one", "host"))
    }

    @Test("The Mac's microphone shows its access and the recording, never a signal claim")
    func hostInput() async throws {
        let backend = MicrophoneBackend()
        try await TrailCommand.execute(
            arguments: ["microphone", "set", "host", "--app", "com.example.app"], environment: backend.environment
        )
        let text = backend.output.withLock { $0 }
        #expect(text.contains("Mac microphone access: authorized"))
        #expect(text.contains("The app is recording."))
        #expect(!text.contains("Sending audio"))
    }

    @Test("A simulator without Trail Microphone says how to install it")
    func driverRequired() {
        let state = MicrophoneState(
            deviceID: "ios:one", supportedSources: [], unsupportedReason: "driverRequired", source: "unsupported",
            injecting: false, pending: false, permission: "unavailable", history: []
        )
        #expect(microphoneDescription(state).contains("trail microphone driver install"))
    }

    @Test("driver status is the default and describes what to do for each state", arguments: [
        (MicrophoneDriverState.Status.installed, "Trail Microphone: installed."),
        (.missing, "Run trail microphone driver install."),
        (.outdated, "Run trail microphone driver install."),
        (.notLoaded, "Restart the Mac if it stays not loaded."),
    ])
    func driverStatus(status: MicrophoneDriverState.Status, line: String) async throws {
        let backend = MicrophoneBackend()
        backend.driver.withLock { $0 = status }
        try await TrailCommand.execute(arguments: ["microphone", "driver"], environment: backend.environment)
        #expect(backend.output.withLock { $0 }.contains(line))
        #expect(backend.driverActions.withLock { $0 }.isEmpty)
    }

    @Test("driver status names the simulators without sound and how to restart them")
    func driverStatusWithoutSound() async throws {
        let backend = MicrophoneBackend()
        backend.driver.withLock { $0 = .installed }
        backend.withoutSound.withLock { $0 = [.init(deviceID: "ios-simulator:A", name: "iPhone A")] }
        try await TrailCommand.execute(arguments: ["microphone", "driver"], environment: backend.environment)
        let output = backend.output.withLock { $0 }
        #expect(output.contains("iPhone A (ios-simulator:A)"))
        #expect(output.contains("trail devices restart <device>"))
    }

    @Test("A simulator without sound says to restart it")
    func restartRequired() {
        let state = MicrophoneState(
            deviceID: "ios-simulator:A", supportedSources: [], unsupportedReason: "restartRequired", source: "unsupported",
            injecting: false, pending: false, permission: "unavailable", history: []
        )
        #expect(microphoneDescription(state).contains("trail devices restart ios-simulator:A"))
    }

    @Test("driver install and remove pass --restart-simulators, off by default")
    func driverRestartSimulators() async throws {
        let backend = MicrophoneBackend()
        try await TrailCommand.execute(
            arguments: ["microphone", "driver", "install", "--json"], environment: backend.environment
        )
        try await TrailCommand.execute(
            arguments: ["microphone", "driver", "install", "--restart-simulators", "--json"], environment: backend.environment
        )
        try await TrailCommand.execute(
            arguments: ["microphone", "driver", "remove", "--confirm", "--restart-simulators", "--json"],
            environment: backend.environment
        )
        #expect(backend.driverActions.withLock { $0 } == [.install, .install, .remove])
        #expect(backend.driverRestarts.withLock { $0 } == [false, true, true])
    }

    @Test("driver status emits the stable envelope")
    func driverStatusJSON() async throws {
        let backend = MicrophoneBackend()
        try await TrailCommand.execute(
            arguments: ["microphone", "driver", "status", "--json"], environment: backend.environment
        )
        let envelope = try JSONDecoder().decode(
            DriverEnvelope.self, from: Data(backend.output.withLock { $0 }.utf8)
        )
        #expect(envelope.command == "microphone.driver.status")
        #expect(envelope.data == MicrophoneDriverState(status: .missing))
    }

    @Test("driver install runs the install action")
    func driverInstall() async throws {
        let backend = MicrophoneBackend()
        try await TrailCommand.execute(
            arguments: ["microphone", "driver", "install", "--json"], environment: backend.environment
        )
        #expect(backend.driverActions.withLock { $0 } == [.install])
        let envelope = try JSONDecoder().decode(
            DriverEnvelope.self, from: Data(backend.output.withLock { $0 }.utf8)
        )
        #expect(envelope.command == "microphone.driver.install")
        #expect(envelope.data == MicrophoneDriverState(status: .installed))
    }

    @Test("driver remove stops without --confirm and removes with it")
    func driverRemove() async throws {
        let backend = MicrophoneBackend()
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["microphone", "driver", "remove"], environment: backend.environment
            )
        }
        #expect(backend.driverActions.withLock { $0 }.isEmpty)
        try await TrailCommand.execute(
            arguments: ["microphone", "driver", "remove", "--confirm", "--json"], environment: backend.environment
        )
        #expect(backend.driverActions.withLock { $0 } == [.remove])
        let envelope = try JSONDecoder().decode(
            DriverEnvelope.self, from: Data(backend.output.withLock { $0 }.utf8)
        )
        #expect(envelope.command == "microphone.driver.remove")
    }

    @Test("get reads the default device and includes recent activity")
    func get() async throws {
        let backend = MicrophoneBackend()
        try await TrailCommand.execute(arguments: ["microphone", "get"], environment: backend.environment)
        let text = backend.output.withLock { $0 }
        #expect(text.contains("Microphone for ios:default"))
        #expect(text.contains("speech finished (2.0 s) \"hello\""))
        #expect(backend.selections.withLock { $0 }.isEmpty)
    }

    @Test("Turning off simulation leaves no audio waiting for a recording")
    func off() async throws {
        let backend = MicrophoneBackend()
        try await TrailCommand.execute(arguments: ["microphone", "set", "off"], environment: backend.environment)
        let text = backend.output.withLock { $0 }
        #expect(text.contains("Source: off"))
        #expect(!text.contains("Waiting for the app to record"))
    }

    @Test("observe reports the current source from the selected device")
    func observe() async throws {
        let backend = MicrophoneBackend()
        try await TrailCommand.execute(
            arguments: ["observe", "microphone", "--device", "ios:one", "--once"],
            environment: backend.environment
        )
        #expect(backend.output.withLock { $0 } ==
            "microphone rev=2 device=ios:one source=file injecting=false pending=false permission=notDetermined\n")
    }

    @Test("saving a multiline speech preset keeps its voice and does not start playback")
    func savePreset() async throws {
        let backend = MicrophoneBackend()
        let text = "Hello\nTrail"
        try await TrailCommand.execute(
            arguments: [
                "microphone", "presets", "save", "speech", "--app", "com.example.app", "--name", "Greeting",
                "--text", text, "--language", "en-US", "--voice", "Example", "--json",
            ],
            environment: backend.environment
        )
        let envelope = try JSONDecoder().decode(PresetEnvelope.self, from: Data(backend.output.withLock { $0 }.utf8))
        let preset = MicrophonePreset(
            name: "Greeting",
            selection: .init(
                source: "speech", applicationID: "com.example.app", text: text, voice: "Example", language: "en-US"
            )
        )
        #expect(envelope.command == "microphone.presets.save")
        #expect(envelope.data == MicrophonePresetCollection(applicationID: "com.example.app", presets: [preset]))
        #expect(backend.selections.withLock { $0 }.isEmpty)
    }

    @Test("deleting a microphone preset without confirmation leaves it in the library")
    func deleteNeedsConfirmation() async throws {
        let backend = MicrophoneBackend()
        await #expect(throws: ExitCode.failure) {
            try await TrailCommand.execute(
                arguments: ["microphone", "presets", "delete", "one", "--app", "com.example.app", "--json"],
                environment: backend.environment
            )
        }
        #expect(backend.errors.withLock { $0 }.contains("confirmation_required"))
        #expect(backend.deletions.withLock { $0 }.isEmpty)
    }

    @Test("a confirmed deletion passes both the app and preset identifier")
    func deletePreset() async throws {
        let backend = MicrophoneBackend()
        try await TrailCommand.execute(
            arguments: ["microphone", "presets", "delete", "one", "--app", "com.example.app", "--confirm"],
            environment: backend.environment
        )
        #expect(backend.output.withLock { $0 } == "No microphone presets saved for com.example.app.\n")
        #expect(backend.deletions.withLock { $0 } == ["com.example.app/one"])
    }

    private struct PresetEnvelope: Decodable {
        let command: String
        let data: MicrophonePresetCollection
    }

    private struct Envelope: Decodable {
        let command: String
        let data: MicrophoneState
    }

    private struct DriverEnvelope: Decodable {
        let command: String
        let data: MicrophoneDriverState
    }
}

private final class MicrophoneBackend: Sendable {
    let selections = Mutex<[MicrophoneSelection]>([])
    let output = Mutex("")
    let errors = Mutex("")
    let deletions = Mutex<[String]>([])
    let driver = Mutex(MicrophoneDriverState.Status.missing)
    let driverActions = Mutex<[MicrophoneDriverAction]>([])
    let driverRestarts = Mutex<[Bool]>([])
    let withoutSound = Mutex<[MicrophoneDriverState.Simulator]>([])

    static func state(_ deviceID: String, _ source: String) -> MicrophoneState {
        MicrophoneState(
            deviceID: deviceID,
            supportedSources: source == "host" ? ["host"] : ["silence", "file", "speech"],
            source: source,
            applicationID: source == "host" ? "com.example.app" : nil,
            injecting: source == "host",
            pending: false,
            permission: source == "host" ? "authorized" : "notDetermined",
            history: [.init(source: "speech", kind: "finished", timestamp: 1, duration: 2, text: "hello")]
        )
    }

    var environment: TrailCommandEnvironment {
        let unexpected = TrailClientError(code: .internal, message: "Unexpected command.")
        var applications = TrailCommandApplicationEnvironment.unavailable
        applications.saveMicrophonePreset = { preset in
            .init(applicationID: preset.selection.applicationID ?? "", presets: [preset])
        }
        applications.deleteMicrophonePreset = { app, id in
            self.deletions.withLock { $0.append("\(app)/\(id)") }
            return .init(applicationID: app, presets: [])
        }
        return TrailCommandEnvironment(
            variables: ["TRAIL_DEVICE": "ios:default"],
            daemonStatus: { .stopped },
            ensureDaemon: { throw unexpected },
            shutdownDaemon: { throw unexpected },
            devices: { throw unexpected },
            sessions: { throw unexpected },
            probeSession: { _ in throw unexpected },
            applications: applications,
            observe: .init(microphone: { deviceID in
                AsyncThrowingStream { stream in
                    stream.yield(.value(Self.state(deviceID, "file"), revision: 2))
                    stream.finish()
                }
            }),
            microphone: { Self.state($0, "silence") },
            setMicrophone: { deviceID, selection in
                self.selections.withLock { $0.append(selection) }
                return Self.state(deviceID, selection.source)
            },
            microphoneDriver: {
                let silent = self.withoutSound.withLock { $0 }
                return MicrophoneDriverState(
                    status: self.driver.withLock { $0 }, openSimulators: silent, simulatorsWithoutSound: silent
                )
            },
            changeMicrophoneDriver: { action, restart in
                self.driverActions.withLock { $0.append(action) }
                self.driverRestarts.withLock { $0.append(restart) }
                return MicrophoneDriverState(status: action == .install ? .installed : .missing)
            },
            openSessionHold: { _ in throw unexpected },
            waitForInterrupt: {
                let interrupts = AsyncStream<Void> { _ in }
                var iterator = interrupts.makeAsyncIterator()
                _ = await iterator.next()
            },
            writeStandardOutput: { line in self.output.withLock { $0 += line } },
            writeStandardError: { line in self.errors.withLock { $0 += line } }
        )
    }
}
