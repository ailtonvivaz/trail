import ArgumentParser
import TrailHost
import Foundation
import Synchronization
import Testing
import TrailClient
import TrailInstallation
@testable import TrailCommandLine

@Suite("Trail Doctor CLI")
struct TrailDoctorCommandTests {
    @Test("doctor prints each platform and the verdict; one ready platform passes")
    func humanReady() async throws {
        let capture = DoctorCLICapture(report: doctorReport(canUseTrail: true))
        try await TrailCommand.execute(arguments: ["doctor"], environment: capture.environment())

        #expect(capture.calls == ["hostReadiness"])
        #expect(capture.standardOutput.contains("iOS: ready (available devices: 2)"))
        #expect(capture.standardOutput.contains("Android"))
        #expect(capture.standardOutput.contains("Ready: iOS\n"))
    }

    @Test("doctor names a physical adapter apart and lists the host checks that did not pass")
    func physicalAdapterLines() async throws {
        let report = HostReadinessReport(
            canUseTrail: true,
            configurationRequired: false,
            probes: [
                HostReadinessProbe(
                    adapterID: "android-emulator", platform: .android, status: .ready,
                    availableDeviceCount: 1, diagnostic: nil
                ),
                HostReadinessProbe(
                    adapterID: "android-device", platform: .android, status: .blocked,
                    availableDeviceCount: 0,
                    diagnostic: SafeDiagnostic(
                        code: "physical_device_none_connected",
                        message: "No physical device is connected with USB debugging or over Wi-Fi."
                    ),
                    environment: .physical,
                    hostChecks: [
                        ReadinessCheck(code: "adb_server", status: .passed),
                        ReadinessCheck(
                            code: "adb_client_match",
                            status: .attention,
                            diagnostic: SafeDiagnostic(
                                code: "adb_server_version_mismatch",
                                message: "The running adb server is not the one this adb belongs to."
                            )
                        ),
                    ]
                ),
            ],
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "doctor")
        )
        let capture = DoctorCLICapture(report: report)
        try await TrailCommand.execute(arguments: ["doctor"], environment: capture.environment())

        let lines = capture.standardOutput.split(separator: "\n").map(String.init)
        #expect(lines.contains("Android: ready (available devices: 1)"))
        #expect(lines.contains {
            $0.hasPrefix("Android device: ") && $0.hasSuffix("[physical_device_none_connected]")
        })
        #expect(lines.contains(
            "  adb_client_match: attention — The running adb server is not the one this adb belongs to."
        ))
        #expect(!capture.standardOutput.contains("adb_server:"))
        #expect(capture.standardOutput.contains("Ready: Android\n"))
    }

    @Test("doctor warns when the data folder is the old Trail's ~/.trail")
    func legacyDataHomeWarning() {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        let legacy = legacyDataHomeLines(
            variables: [TrailProduct.homeEnvironmentKey: "/Users/someone/.trail"],
            homeDirectory: home
        )
        #expect(legacy.joined(separator: "\n").contains("the old Trail's folder"))
        #expect(legacy.joined(separator: "\n").contains(TrailProduct.homeEnvironmentKey))

        #expect(legacyDataHomeLines(
            variables: [TrailProduct.homeEnvironmentKey: "/Users/someone/elsewhere"],
            homeDirectory: home
        ).isEmpty)
        #expect(legacyDataHomeLines(variables: [:], homeDirectory: home).isEmpty)
    }

    @Test("doctor --json emits the canonical report in one envelope")
    func json() async throws {
        let capture = DoctorCLICapture(report: doctorReport(canUseTrail: true))
        try await TrailCommand.execute(arguments: ["doctor", "--json"], environment: capture.environment())

        let lines = capture.standardOutput.split(separator: "\n")
        #expect(lines.count == 1)
        let data = try #require(lines.first?.data(using: .utf8))
        let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(envelope["command"] as? String == "doctor")
        #expect(envelope["status"] as? String == "success")
        let payload = try #require(envelope["data"] as? [String: Any])
        #expect(payload["canUseTrail"] as? Bool == true)
        #expect((payload["probes"] as? [Any])?.count == 2)
    }

    @Test("doctor exits non-zero after printing the report when no platform can run Trail")
    func failsWhenNoPlatformIsReady() async throws {
        let capture = DoctorCLICapture(report: doctorReport(canUseTrail: false))
        await #expect(throws: ExitCode.failure) {
            try await TrailCommand.execute(arguments: ["doctor", "--json"], environment: capture.environment())
        }
        let data = try #require(capture.standardOutput.data(using: .utf8))
        let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(envelope["status"] as? String == "success")
        #expect((envelope["data"] as? [String: Any])?["canUseTrail"] as? Bool == false)

        let human = DoctorCLICapture(report: doctorReport(canUseTrail: false))
        await #expect(throws: ExitCode.failure) {
            try await TrailCommand.execute(arguments: ["doctor"], environment: human.environment())
        }
        #expect(human.standardOutput.contains("Not ready: no platform can run Trail on \(TrailHostWording.thisHost).\n"))
    }

    @Test("doctor --fix adb-server without --confirm prints the warning, asks for --confirm and restarts nothing")
    func fixWithoutConfirmation() async throws {
        let capture = DoctorCLICapture(report: doctorReport(canUseTrail: true))
        await #expect(throws: ExitCode.failure) {
            try await TrailCommand.execute(
                arguments: ["doctor", "--fix", "adb-server"], environment: capture.environment()
            )
        }
        #expect(capture.calls == [])
        #expect(capture.standardError.contains(ADBServerRestartNotice.warning))
        #expect(capture.standardError.contains("--confirm"))
    }

    @Test("doctor --fix adb-server --confirm restarts the server, then runs the normal doctor")
    func fixWithConfirmation() async throws {
        let capture = DoctorCLICapture(report: doctorReport(canUseTrail: true))
        try await TrailCommand.execute(
            arguments: ["doctor", "--fix", "adb-server", "--confirm"], environment: capture.environment()
        )
        #expect(capture.calls == ["restartADBServer", "hostReadiness"])
        #expect(capture.standardOutput.contains("Ready: iOS\n"))
    }

    @Test("doctor --fix takes only adb-server, and --confirm needs --fix")
    func fixValidation() async throws {
        let capture = DoctorCLICapture(report: doctorReport(canUseTrail: true))
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(arguments: ["doctor", "--fix", "other"], environment: capture.environment())
        }
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(arguments: ["doctor", "--confirm"], environment: capture.environment())
        }
        #expect(capture.calls == [])
    }

    @Test("doctor fails with the error envelope when the daemon cannot answer")
    func failsWhenDaemonUnreachable() async throws {
        let capture = DoctorCLICapture(report: nil)
        await #expect(throws: ExitCode.failure) {
            try await TrailCommand.execute(arguments: ["doctor", "--json"], environment: capture.environment())
        }
        let data = try #require(capture.standardOutput.data(using: .utf8))
        let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(envelope["command"] as? String == "doctor")
        #expect(envelope["status"] as? String != "success")
        #expect(envelope["data"] == nil)
    }
}

private func doctorReport(canUseTrail: Bool) -> HostReadinessReport {
    let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "doctor")
    let ios = canUseTrail
        ? HostReadinessProbe(
            adapterID: "ios-simulator", platform: .ios, status: .ready,
            availableDeviceCount: 2, diagnostic: nil
        )
        : HostReadinessProbe(
            adapterID: "ios-simulator", platform: .ios, status: .notConfigured,
            availableDeviceCount: 0,
            diagnostic: SafeDiagnostic(code: "xcode_not_installed", message: "No Xcode."),
            setupReason: .xcodeNotInstalled
        )
    let android = HostReadinessProbe(
        adapterID: "android-emulator", platform: .android, status: .notConfigured,
        availableDeviceCount: 0,
        diagnostic: SafeDiagnostic(code: "android_sdk_not_found", message: "No SDK."),
        setupReason: .androidSDKNotFound
    )
    return HostReadinessReport(
        canUseTrail: canUseTrail,
        configurationRequired: !canUseTrail,
        probes: [ios, android],
        metadata: metadata
    )
}

private final class DoctorCLICapture: Sendable {
    private struct State: Sendable {
        var calls: [String] = []
        var standardOutput = ""
        var standardError = ""
    }

    private let state = Mutex(State())
    private let report: HostReadinessReport?

    init(report: HostReadinessReport?) { self.report = report }

    var calls: [String] { state.withLock { $0.calls } }
    var standardOutput: String { state.withLock { $0.standardOutput } }
    var standardError: String { state.withLock { $0.standardError } }

    func environment() -> TrailCommandEnvironment {
        let unexpected = TrailClientError(code: .internal, message: "unexpected")
        return TrailCommandEnvironment(
            variables: [:],
            daemonStatus: { .stopped },
            hostReadiness: {
                self.state.withLock { $0.calls.append("hostReadiness") }
                guard let report = self.report else {
                    throw TrailClientError(code: .daemonUnavailable, message: "No daemon.")
                }
                return report
            },
            ensureDaemon: { throw unexpected },
            shutdownDaemon: { throw unexpected },
            devices: { throw unexpected },
            sessions: { throw unexpected },
            probeSession: { _ in throw unexpected },
            pairing: {
                var pairing = TrailCommandDevicePairingEnvironment.unavailable
                pairing.restartADBServer = { self.state.withLock { $0.calls.append("restartADBServer") } }
                return pairing
            }(),
            openSessionHold: { _ in throw unexpected },
            waitForInterrupt: {},
            writeStandardOutput: { value in self.state.withLock { $0.standardOutput += value } },
            writeStandardError: { value in self.state.withLock { $0.standardError += value } }
        )
    }
}
