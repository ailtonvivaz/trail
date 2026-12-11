import ArgumentParser
import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

/// QR codes are drawn with Core Image: off the Mac, pairing by QR answers capability_unavailable.
private let hostDrawsQRCodes = (try? PhysicalDevicePairingQRCode(payload: "trail")) != nil

@Suite("Trail CLI device Wi-Fi")
struct TrailDevicePairingCommandTests {
    private static let payload = "WIFI:T:ADB;S:trail-1a2b3c4d;P:9f8e7d6c5b4a;;"
    private static let code = "482916"

    /// `devices pair` and `devices pairing` are not registered while
    /// `TrailClientFeatures.androidWirelessPairing` is off, so the tests parse them directly.
    private static func executeHidden(
        arguments: [String],
        environment: TrailCommandEnvironment
    ) async throws {
        precondition(arguments.starts(with: ["devices"]), "hidden pairing commands live under devices")
        let rest = Array(arguments.dropFirst(2))
        try await TrailCommandContext.$environment.withValue(environment) {
            var command: any ParsableCommand = arguments[1] == "pair"
                ? try DevicePairCommand.parse(rest)
                : try DevicePairingCommand.parse(rest)
            if var asyncCommand = command as? any AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        }
    }

    @Test("pair and pairing are not registered while the feature switch is off")
    func pairingNotRegistered() async {
        #expect(!TrailClientFeatures.androidWirelessPairing)
        for name in ["pair", "pairing"] {
            do {
                try await TrailCommand.execute(
                    arguments: ["devices", name],
                    environment: PairingBackend().environment(capture: PairingCapture())
                )
                Issue.record("devices \(name) must not be a command")
            } catch {
                // Unknown subcommand.
            }
        }
    }

    @Test("wifi, connect and disconnect call the daemon once and print the device")
    func connections() async throws {
        let backend = PairingBackend()
        let capture = PairingCapture()

        try await TrailCommand.execute(
            arguments: ["devices", "wifi", "android-device:MOTO"],
            environment: backend.environment(capture: capture)
        )
        try await TrailCommand.execute(
            arguments: ["devices", "connect", "192.168.1.20:41555", "--json"],
            environment: backend.environment(capture: capture)
        )
        try await TrailCommand.execute(
            arguments: ["devices", "disconnect", "[fe80::1]:41555"],
            environment: backend.environment(capture: capture)
        )

        #expect(
            backend.calls == [
                "wifi:android-device:MOTO", "connect:192.168.1.20:41555", "disconnect:[fe80::1]:41555",
            ])
        #expect(capture.standardOutput.contains("android-device:MOTO is set up for Wi-Fi"))
        #expect(capture.standardOutput.contains("\"command\":\"devices.connect\""))
        #expect(capture.standardOutput.contains("Wi-Fi route [fe80::1]:41555 dropped."))
    }

    @Test("disconnect takes exactly one of the address or --device")
    func disconnectRequiresExactlyOneTarget() async {
        for arguments in [
            ["devices", "disconnect"],
            ["devices", "disconnect", "10.0.0.2:5555", "--device", "android-device:MOTO"],
        ] {
            let backend = PairingBackend()
            let capture = PairingCapture()
            do {
                try await TrailCommand.execute(arguments: arguments, environment: backend.environment(capture: capture))
                Issue.record("Expected the disconnect to be refused: \(arguments)")
            } catch {
                // Argument validation fails before any call.
            }
            #expect(backend.calls.isEmpty)
        }
    }

    @Test("disconnect --device drops every Wi-Fi route of the device")
    func disconnectByDevice() async throws {
        let backend = PairingBackend()
        let capture = PairingCapture()
        try await TrailCommand.execute(
            arguments: ["devices", "disconnect", "--device", "android-device:MOTO"],
            environment: backend.environment(capture: capture)
        )
        #expect(backend.calls == ["disconnect-device:android-device:MOTO"])
        #expect(capture.standardOutput.contains("Wi-Fi of android-device:MOTO disconnected."))
    }

    @Test("a Wi-Fi failure prints the guidance for its diagnostic")
    func wifiFailureGuidance() async {
        let backend = PairingBackend(
            wifiFailure: TrailClientError(
                code: .hostTransportUnavailable,
                message: "No route to host.",
                details: [.init(key: "diagnostic", value: "adb_local_network_denied")]
            )
        )
        let capture = PairingCapture()
        do {
            try await TrailCommand.execute(
                arguments: ["devices", "wifi", "android-device:MOTO"],
                environment: backend.environment(capture: capture)
            )
            Issue.record("Expected the Wi-Fi switch to fail")
        } catch {
            // `runCommand` printed the failure before returning ExitCode.failure.
        }
        #expect(capture.standardError.contains("Local Network"))
        #expect(capture.standardError.contains("adb kill-server"))
    }

    @Test("pair by QR without a terminal fails before starting anything and draws nothing")
    func qrWithoutTerminal() async {
        let backend = PairingBackend()
        let capture = PairingCapture()
        do {
            try await Self.executeHidden(
                arguments: ["devices", "pair"],
                environment: backend.environment(capture: capture, standardOutputIsTTY: false)
            )
            Issue.record("Expected a QR pairing without a terminal to fail")
        } catch {
            // The error is printed by runCommand.
        }
        #expect(backend.calls.isEmpty)
        #expect(capture.standardError.contains("invalid_argument"))
        #expect(!capture.standardOutput.contains("\u{1B}["))
        #expect(!capture.everything.contains("9f8e7d6c5b4a"))
    }

    @Test("--desktop rejects pairing by code and starts nothing")
    func desktopFlagRejectsCode() async {
        for flag in ["--code", "--code-stdin"] {
            let backend = PairingBackend()
            let capture = PairingCapture()
            do {
                try await Self.executeHidden(
                    arguments: ["devices", "pair", "--desktop", flag],
                    environment: backend.environment(capture: capture, standardInputIsTTY: true, standardOutputIsTTY: true)
                )
                Issue.record("Expected --desktop with \(flag) to fail")
            } catch {
                // The validation error is printed by the parser.
            }
            #expect(backend.calls.isEmpty)
        }
    }

    @Test("--desktop needs no terminal, opens the pairing link and draws nothing")
    func desktopFlagDoesNotNeedTTY() async throws {
        let backend = PairingBackend(
            started: pairingTicket(method: .qr, state: .waitingForScan, payload: Self.payload),
            changes: [[pairing(state: .connected, deviceID: "android-device:MOTO")]]
        )
        let capture = PairingCapture()
        try await Self.executeHidden(
            arguments: ["devices", "pair", "--desktop"],
            environment: backend.environment(capture: capture, standardOutputIsTTY: false)
        )
        #expect(backend.calls.count == 3)
        #expect(backend.calls[0] == "start:qr:code=false:address=nil")
        #expect(backend.calls[1].hasPrefix("open:trail://pairing?id="))
        #expect(backend.calls[2] == "observe")
        #expect(capture.standardError.contains("Scan the QR code shown in Trail Desktop."))
        #expect(!capture.standardOutput.contains("Pair device with QR code"))
        #expect(!capture.everything.contains("9f8e7d6c5b4a"))
        #expect(!backend.calls.joined().contains("9f8e7d6c5b4a"))
    }

    @Test("--desktop cancels the attempt when the Desktop cannot be opened")
    func desktopOpenFailureCancelsAttempt() async {
        let backend = PairingBackend(
            started: pairingTicket(method: .qr, state: .waitingForScan, payload: Self.payload),
            desktopOpenFailure: TrailClientError(
                code: .capabilityUnavailable,
                message: "Trail Desktop could not be opened."
            )
        )
        let capture = PairingCapture()
        do {
            try await Self.executeHidden(
                arguments: ["devices", "pair", "--desktop"],
                environment: backend.environment(capture: capture)
            )
            Issue.record("Expected the failed open to fail the command")
        } catch {
            // The error is printed by runCommand.
        }
        #expect(backend.calls.first == "start:qr:code=false:address=nil")
        #expect(backend.calls.last?.hasPrefix("cancel:") == true)
        #expect(!backend.calls.contains("observe"))
        #expect(capture.standardError.contains("could not be opened"))
        #expect(!capture.everything.contains("9f8e7d6c5b4a"))
    }

    @Test("pair by QR on a terminal draws the code, follows the attempt and never prints the payload", .enabled(if: hostDrawsQRCodes, "this host draws no QR code"))
    func qrOnTerminal() async throws {
        let backend = PairingBackend(
            started: pairingTicket(method: .qr, state: .waitingForScan, payload: Self.payload),
            changes: [
                [pairing(state: .waitingForScan)],
                [pairing(state: .pairing)],
                [pairing(state: .connected, deviceID: "android-device:MOTO")],
            ]
        )
        let capture = PairingCapture()

        try await Self.executeHidden(
            arguments: ["devices", "pair"],
            environment: backend.environment(capture: capture, standardOutputIsTTY: true)
        )

        #expect(backend.calls == ["start:qr:code=false:address=nil", "observe"])
        #expect(capture.standardOutput.contains("\u{1B}["))
        #expect(capture.standardOutput.contains("█") || capture.standardOutput.contains("▀"))
        #expect(capture.standardOutput.contains("Pair device with QR code"))
        #expect(capture.standardOutput.contains("Paired and connected: android-device:MOTO."))
        #expect(!capture.everything.contains("9f8e7d6c5b4a"))
        #expect(!capture.everything.contains("WIFI:T:ADB"))
        #expect(!capture.everything.contains("trail-1a2b3c4d"))
    }

    @Test("--json never carries the QR payload, and the code goes to stderr only as a drawing", .enabled(if: hostDrawsQRCodes, "this host draws no QR code"))
    func qrJSON() async throws {
        let backend = PairingBackend(
            started: pairingTicket(method: .qr, state: .waitingForScan, payload: Self.payload),
            changes: [[pairing(state: .connected, deviceID: "android-device:MOTO")]]
        )
        let capture = PairingCapture()

        try await Self.executeHidden(
            arguments: ["devices", "pair", "--qr", "--json"],
            environment: backend.environment(capture: capture, standardOutputIsTTY: true)
        )

        #expect(capture.standardOutput.contains("\"command\":\"devices.pair\""))
        #expect(capture.standardOutput.contains("\"state\":\"connected\""))
        #expect(!capture.standardOutput.contains("\u{1B}["))
        #expect(!capture.standardOutput.contains("9f8e7d6c5b4a"))
        #expect(!capture.standardOutput.contains("qrPayload"))
        #expect(!capture.everything.contains("9f8e7d6c5b4a"))
    }

    @Test("--code-stdin reads the code from stdin, ends paired-not-connected with exit 0 and the connect hint")
    func codeFromStdin() async throws {
        let backend = PairingBackend(
            started: pairingTicket(method: .code, state: .pairing, payload: nil),
            changes: [[pairing(method: .code, state: .pairedNotConnected, deviceID: "android-device:MOTO")]]
        )
        let capture = PairingCapture()

        try await Self.executeHidden(
            arguments: ["devices", "pair", "--code-stdin", "--address", "192.168.1.20:37099"],
            environment: backend.environment(capture: capture, stdin: Self.code + "\n")
        )

        #expect(backend.calls == ["start:code:code=true:address=192.168.1.20:37099", "observe"])
        #expect(backend.receivedCodes == [Self.code])
        #expect(capture.standardOutput.contains("trail devices connect <ip:port>"))
        #expect(!capture.everything.contains(Self.code))

        let json = PairingCapture()
        let again = PairingBackend(
            started: pairingTicket(method: .code, state: .pairing, payload: nil),
            changes: [[pairing(method: .code, state: .pairedNotConnected, deviceID: "android-device:MOTO")]]
        )
        try await Self.executeHidden(
            arguments: ["devices", "pair", "--code-stdin", "--json"],
            environment: again.environment(capture: json, stdin: Self.code)
        )
        #expect(json.standardOutput.contains("\"state\":\"pairedNotConnected\""))
        #expect(!json.everything.contains(Self.code))
    }

    @Test("--code prompts without echo on a terminal and refuses without one")
    func codePrompt() async throws {
        let backend = PairingBackend(
            started: pairingTicket(method: .code, state: .pairing, payload: nil),
            changes: [[pairing(method: .code, state: .connected, deviceID: "android-device:MOTO")]]
        )
        let capture = PairingCapture()
        try await Self.executeHidden(
            arguments: ["devices", "pair", "--code"],
            environment: backend.environment(capture: capture, standardInputIsTTY: true, secret: Self.code)
        )
        #expect(backend.receivedCodes == [Self.code])
        #expect(backend.prompts == ["Pairing code (6 digits): "])
        #expect(!capture.everything.contains(Self.code))

        let refused = PairingBackend()
        let refusedCapture = PairingCapture()
        do {
            try await Self.executeHidden(
                arguments: ["devices", "pair", "--code"],
                environment: refused.environment(capture: refusedCapture, standardInputIsTTY: false)
            )
            Issue.record("Expected --code without a terminal to fail")
        } catch {
            // The error is printed by runCommand.
        }
        #expect(refused.calls.isEmpty)
        #expect(refusedCapture.standardError.contains("--code-stdin"))
    }

    @Test("a malformed code is refused without echoing it")
    func malformedCode() async {
        let backend = PairingBackend()
        let capture = PairingCapture()
        do {
            try await Self.executeHidden(
                arguments: ["devices", "pair", "--code-stdin"],
                environment: backend.environment(capture: capture, stdin: "12ab56\n")
            )
            Issue.record("Expected a malformed code to fail")
        } catch {
            // The error is printed by runCommand.
        }
        #expect(backend.calls.isEmpty)
        #expect(!capture.everything.contains("12ab56"))
    }

    @Test("the code is never an argument and options that do not combine are refused")
    func argumentSurface() async {
        for arguments in [
            ["devices", "pair", "--code", "482916"],
            ["devices", "pair", "--code-stdin", "482916"],
            ["devices", "pair", "--qr", "--code-stdin"],
            ["devices", "pair", "--code", "--code-stdin"],
            ["devices", "pair", "--address", "192.168.1.20:37099"],
            ["devices", "pair", "--qr", "--address", "192.168.1.20:37099"],
            ["devices", "pair", "--timeout", "0"],
            ["devices", "pairing", "pairing-1", "--wait", "5", "--cancel"],
            ["devices", "pairing", "pairing-1", "--wait", "121"],
        ] {
            await #expect(throws: (any Error).self, "\(arguments)") {
                _ = try await TrailCommand.asyncParseAsRoot(arguments)
            }
        }
    }

    @Test("a pairing that fails exits with the diagnostic and its guidance")
    func failure() async {
        let backend = PairingBackend(
            started: pairingTicket(method: .code, state: .pairing, payload: nil),
            changes: [[
                pairing(
                    method: .code,
                    state: .failed,
                    diagnostic: SafeDiagnostic(code: "pairing_rejected", message: "The device refused the code.")
                )
            ]]
        )
        let capture = PairingCapture()
        do {
            try await Self.executeHidden(
                arguments: ["devices", "pair", "--code-stdin"],
                environment: backend.environment(capture: capture, stdin: Self.code)
            )
            Issue.record("Expected a rejected pairing to fail")
        } catch {
            // The error is printed by runCommand.
        }
        #expect(capture.standardError.contains("The device refused the code."))
        #expect(!capture.everything.contains(Self.code))
    }

    @Test("an interrupted pairing is cancelled", .enabled(if: hostDrawsQRCodes, "this host draws no QR code"))
    func interrupted() async {
        let backend = PairingBackend(
            started: pairingTicket(method: .qr, state: .waitingForScan, payload: Self.payload),
            changes: [[pairing(state: .waitingForScan)]],
            keepOpen: true
        )
        let capture = PairingCapture()
        do {
            try await Self.executeHidden(
                arguments: ["devices", "pair"],
                environment: backend.environment(
                    capture: capture,
                    standardOutputIsTTY: true,
                    interrupt: .immediately
                )
            )
            Issue.record("Expected an interrupted pairing to fail")
        } catch {
            // The error is printed by runCommand.
        }
        #expect(backend.calls.contains("cancel:pairing-1"))
        #expect(capture.standardError.contains("cancelled"))
    }

    @Test("pairing reads, waits and cancels, and never prints the QR payload")
    func pairingCommand() async throws {
        let backend = PairingBackend(
            read: pairingTicket(method: .qr, state: .waitingForScan, payload: Self.payload),
            changes: [[pairing(state: .connected, deviceID: "android-device:MOTO")]]
        )
        let capture = PairingCapture()

        try await Self.executeHidden(
            arguments: ["devices", "pairing", "pairing-1", "--json"],
            environment: backend.environment(capture: capture)
        )
        try await Self.executeHidden(
            arguments: ["devices", "pairing", "pairing-1", "--wait", "30"],
            environment: backend.environment(capture: capture)
        )
        try await Self.executeHidden(
            arguments: ["devices", "pairing", "pairing-1", "--cancel"],
            environment: backend.environment(capture: capture)
        )

        #expect(backend.calls == ["read:pairing-1", "read:pairing-1", "observe", "cancel:pairing-1"])
        #expect(capture.standardOutput.contains("\"state\":\"waitingForScan\""))
        #expect(capture.standardOutput.contains("Paired and connected: android-device:MOTO."))
        #expect(!capture.everything.contains("9f8e7d6c5b4a"))
    }

    @Test("observe devicePairings prints one line per change without any secret")
    func observePairings() async throws {
        let backend = PairingBackend(
            changes: [
                [pairing(state: .waitingForScan)],
                [pairing(state: .failed, diagnostic: SafeDiagnostic(code: "pairing_expired", message: "Expired."))],
            ]
        )
        let capture = PairingCapture()

        try await TrailCommand.execute(
            arguments: ["observe", "devicePairings"],
            environment: backend.environment(capture: capture)
        )

        #expect(
            capture.standardOutput.split(separator: "\n").map(String.init) == [
                "devicePairings rev=1 count=1: pairing-1 qr waitingForScan",
                "devicePairings rev=2 count=1: pairing-1 qr failed [pairing_expired]",
            ])

        let refused = PairingCapture()
        do {
            try await TrailCommand.execute(
                arguments: ["observe", "devicePairings", "--device", "android:one", "--json"],
                environment: backend.environment(capture: refused)
            )
            Issue.record("Expected --device to be refused for a global topic")
        } catch {
            // `runCommand` printed the stable error envelope before returning ExitCode.failure.
        }
        #expect(refused.standardOutput.contains("invalid_argument"))
    }
}

// MARK: - Fixtures

private let pairingMetadata = ResponseMetadata(protocolVersion: .current, correlationID: "corr-pairing")

private func pairing(
    method: PhysicalDevicePairingMethod = .qr,
    state: PhysicalDevicePairingState,
    deviceID: String? = nil,
    diagnostic: SafeDiagnostic? = nil
) -> PhysicalDevicePairing {
    PhysicalDevicePairing(
        id: "pairing-1",
        platform: .android,
        method: method,
        state: state,
        deviceID: deviceID,
        diagnostic: diagnostic,
        startedAt: Date(timeIntervalSince1970: 1_800_000_000),
        expiresAt: Date(timeIntervalSince1970: 1_800_000_120)
    )
}

private func pairingTicket(
    method: PhysicalDevicePairingMethod,
    state: PhysicalDevicePairingState,
    payload: String?
) -> PhysicalDevicePairingTicket {
    PhysicalDevicePairingTicket(
        pairing: pairing(method: method, state: state),
        qrPayload: payload,
        metadata: pairingMetadata
    )
}

private enum InterruptMode {
    case never
    case immediately
}

private final class PairingBackend: Sendable {
    private let recorded = Mutex<[String]>([])
    private let codes = Mutex<[String]>([])
    private let promptsRecorded = Mutex<[String]>([])
    private let started: PhysicalDevicePairingTicket
    private let read: PhysicalDevicePairingTicket
    private let changes: [[PhysicalDevicePairing]]
    private let keepOpen: Bool
    private let wifiFailure: TrailClientError?
    private let desktopOpenFailure: TrailClientError?

    init(
        started: PhysicalDevicePairingTicket = pairingTicket(method: .qr, state: .waitingForScan, payload: nil),
        read: PhysicalDevicePairingTicket = pairingTicket(method: .qr, state: .waitingForScan, payload: nil),
        changes: [[PhysicalDevicePairing]] = [],
        keepOpen: Bool = false,
        wifiFailure: TrailClientError? = nil,
        desktopOpenFailure: TrailClientError? = nil
    ) {
        self.started = started
        self.read = read
        self.changes = changes
        self.keepOpen = keepOpen
        self.wifiFailure = wifiFailure
        self.desktopOpenFailure = desktopOpenFailure
    }

    var calls: [String] { recorded.withLock { $0 } }
    var receivedCodes: [String] { codes.withLock { $0 } }
    var prompts: [String] { promptsRecorded.withLock { $0 } }

    private func record(_ call: String) {
        recorded.withLock { $0.append(call) }
    }

    func environment(
        capture: PairingCapture,
        standardInputIsTTY: Bool = false,
        standardOutputIsTTY: Bool = false,
        stdin: String = "",
        secret: String? = nil,
        interrupt: InterruptMode = .never
    ) -> TrailCommandEnvironment {
        let changes = changes
        let keepOpen = keepOpen
        let wifiFailure = wifiFailure
        let desktopOpenFailure = desktopOpenFailure
        let started = started
        let read = read
        let pairingEnvironment = TrailCommandDevicePairingEnvironment(
            start: { method, code, address in
                self.record("start:\(method.rawValue):code=\(code != nil):address=\(address ?? "nil")")
                if let code { self.codes.withLock { $0.append(code) } }
                return started
            },
            read: { id in
                self.record("read:\(id)")
                return read
            },
            cancel: { id in
                self.record("cancel:\(id)")
                return pairing(state: .cancelled)
            },
            connect: { address in
                self.record("connect:\(address)")
                return PhysicalDeviceConnectionResult(deviceID: "android-device:MOTO", metadata: pairingMetadata)
            },
            disconnect: { address in
                self.record("disconnect:\(address)")
                return PhysicalDeviceConnectionResult(deviceID: nil, metadata: pairingMetadata)
            },
            disconnectDevice: { deviceID in
                self.record("disconnect-device:\(deviceID)")
                return PhysicalDeviceConnectionResult(deviceID: deviceID, metadata: pairingMetadata)
            },
            useOverWifi: { deviceID in
                self.record("wifi:\(deviceID)")
                if let wifiFailure { throw wifiFailure }
                return PhysicalDeviceConnectionResult(deviceID: deviceID, metadata: pairingMetadata)
            },
            observe: {
                self.record("observe")
                return AsyncThrowingStream { continuation in
                    for (index, pairings) in changes.enumerated() {
                        continuation.yield(.value(
                            PhysicalDevicePairingList(pairings: pairings, metadata: pairingMetadata),
                            revision: UInt64(index + 1)
                        ))
                    }
                    guard keepOpen else {
                        continuation.finish()
                        return
                    }
                    let idle = Task {
                        try? await Task.sleep(for: .seconds(60))
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in idle.cancel() }
                }
            },
            readSecret: { prompt in
                self.promptsRecorded.withLock { $0.append(prompt) }
                return secret
            },
            standardInputIsTTY: standardInputIsTTY,
            standardOutputIsTTY: standardOutputIsTTY,
            openDesktopLink: { url in
                self.record("open:\(url.absoluteString)")
                if let desktopOpenFailure { throw desktopOpenFailure }
            }
        )
        return TrailCommandEnvironment(
            daemonStatus: { .stopped },
            ensureDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            shutdownDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
            devices: { throw TrailClientError(code: .internal, message: "unexpected") },
            sessions: { throw TrailClientError(code: .internal, message: "unexpected") },
            probeSession: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            pairing: pairingEnvironment,
            observe: pairingObservation(pairingEnvironment),
            openSessionHold: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
            readStandardInput: { Data(stdin.utf8) },
            waitForInterrupt: {
                switch interrupt {
                case .immediately:
                    // Let the attempt start and draw first.
                    try? await Task.sleep(for: .milliseconds(100))
                case .never:
                    try? await Task.sleep(for: .seconds(3600))
                }
            },
            waitForDuration: { _ in try await Task.sleep(for: .seconds(3600)) },
            writeStandardOutput: { capture.appendStandardOutput($0) },
            writeStandardError: { capture.appendStandardError($0) }
        )
    }
}

private func pairingObservation(
    _ environment: TrailCommandDevicePairingEnvironment
) -> TrailCommandObservationEnvironment {
    var observation = TrailCommandObservationEnvironment.unavailable
    observation.devicePairings = environment.observe
    return observation
}

private final class PairingCapture: Sendable {
    private struct State: Sendable {
        var standardOutput = ""
        var standardError = ""
    }

    private let state = Mutex(State())
    var standardOutput: String { state.withLock { $0.standardOutput } }
    var standardError: String { state.withLock { $0.standardError } }
    var everything: String { state.withLock { $0.standardOutput + $0.standardError } }

    func appendStandardOutput(_ value: String) {
        state.withLock { $0.standardOutput += value }
    }

    func appendStandardError(_ value: String) {
        state.withLock { $0.standardError += value }
    }
}
