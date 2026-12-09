import Foundation
import TrailAndroidADB
import TrailAndroidShared
import TrailRuntime

/// What the host checks need from the adb server: its protocol version (`host:version`).
public protocol ADBServerVersionReading: Sendable {
    func serverVersion() async throws -> Int
}

extension ADBServerClient: ADBServerVersionReading {}

/// What the host checks found: the checks themselves, plus the facts the probe builds on.
struct AndroidHostReadinessOutcome: Sendable, Hashable {
    let hostChecks: [ReadinessCheck]
    /// The adb the Doctor resolved, as it reported itself. Nil without a resolved adb.
    let toolchain: HostToolchainEvidence?
    /// False when the adb server did not answer, even after Trail started it once.
    let serverReachable: Bool

    /// The `adb_server` check's diagnostic, when the server is out.
    var serverDiagnostic: SafeDiagnostic? {
        hostChecks.first { $0.code == AndroidHostReadinessChecks.serverCode }?.diagnostic
    }
}

/// What `adb version` printed: the client's protocol version (`1.0.N`, the same N the server's
/// `host:version` answers) and the SDK platform-tools version (`Version 37.0.1-14910828`).
struct AndroidADBClientVersion: Sendable, Hashable {
    let protocolVersion: Int
    /// Platform-tools version without the build suffix, e.g. `37.0.1`.
    let toolsVersion: String?
    /// The build suffix after the dash, e.g. `14910828`.
    let toolsBuild: String?

    /// Pure parse of `adb version` standard output; nil when the first line is not the banner.
    static func parse(_ output: String) -> Self? {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let banner = "Android Debug Bridge version "
        guard let first = lines.first(where: { $0.hasPrefix(banner) }),
              let last = first.dropFirst(banner.count).split(separator: ".").last,
              let protocolVersion = Int(last)
        else { return nil }
        var tools: String?
        var build: String?
        if let line = lines.first(where: { $0.hasPrefix("Version ") }) {
            let raw = String(line.dropFirst("Version ".count))
            let parts = raw.split(separator: "-", maxSplits: 1).map(String.init)
            tools = parts.first.flatMap { $0.isEmpty ? nil : $0 }
            build = parts.count > 1 ? parts[1] : nil
        }
        return Self(protocolVersion: protocolVersion, toolsVersion: tools, toolsBuild: build)
    }
}

/// The Doctor's host-wide checks of physical Android: the adb server and the adb client Trail
/// resolved. Read-only except for one thing: when nothing listens
/// on port 5037, the adb of the SDK is asked to `start-server` once. Trail never kills or
/// restarts a server.
struct AndroidHostReadinessChecks: Sendable {
    static let serverCode = "adb_server"
    static let clientMatchCode = "adb_client_match"
    static let mdnsCode = "adb_mdns"
    static let localNetworkCode = "adb_local_network"
    static let adbVersionTimeoutNanoseconds: UInt64 = 5_000_000_000
    static let startServerTimeoutNanoseconds: UInt64 = 15_000_000_000

    private static let logger = TrailLogger(.android, "device.doctor")

    /// The SDK adb the daemon resolved; nil when Sessions are not configured.
    let adbPath: String?
    let serverReader: any ADBServerVersionReading
    let executor: any AndroidCommandExecuting
    /// Called only when the server is down: true exactly once per process, so `start-server` runs
    /// at most once however many probes follow.
    let claimServerStart: @Sendable () -> Bool
    /// Reads the server's mDNS (`host:mdns:check`); nil skips the `adb_mdns` check.
    var mdns: (any ADBPairingControlling)?
    /// The wireless pairing's evidence about Local Network access; nil skips `adb_local_network`.
    var localNetwork: (@Sendable () async -> AndroidLocalNetworkEvidence)?
    /// Called after the once-per-process `start-server` when the server then answered: the listening
    /// server is Trail's, and the record says so.
    var recordServerStart: (@Sendable (Date) async -> Void)?
    /// Who started the server that listens; nil leaves the `adb_local_network` check without it.
    var adbServerStarter: (@Sendable () async -> AndroidADBServerStarter)?

    func run() async throws -> AndroidHostReadinessOutcome {
        var serverVersion = await readServerVersion()
        if serverVersion == nil, let adbPath, claimServerStart() {
            let startedAt = Date()
            await startServer(adbPath: adbPath)
            serverVersion = await readServerVersion()
            if serverVersion != nil { await recordServerStart?(startedAt) }
        }
        let client = await adbPath.asyncFlatMap { await readClientVersion(adbPath: $0) }

        var checks: [ReadinessCheck] = []
        checks.append(try Self.serverCheck(version: serverVersion))
        if let serverVersion {
            checks.append(try Self.clientMatchCheck(
                adbPath: adbPath,
                client: client,
                serverVersion: serverVersion
            ))
            if let mdns {
                checks.append(try await Self.mdnsCheck(mdns))
            }
            if let localNetwork {
                let evidence = await localNetwork()
                var starter: AndroidADBServerStarter?
                if case .denied = evidence { starter = await adbServerStarter?() }
                if let check = try Self.localNetworkCheck(evidence, starter: starter) {
                    checks.append(check)
                }
            }
        }
        let toolchain = adbPath.flatMap { path in
            client?.toolsVersion.map {
                HostToolchainEvidence(
                    selection: "android_sdk",
                    path: path,
                    version: $0,
                    build: client?.toolsBuild
                )
            }
        }
        return AndroidHostReadinessOutcome(
            hostChecks: checks,
            toolchain: toolchain,
            serverReachable: serverVersion != nil
        )
    }

    /// The adb of the SDK, as it reports itself, for the toolchain evidence alone.
    func toolchainEvidence() async -> HostToolchainEvidence? {
        guard let adbPath, let client = await readClientVersion(adbPath: adbPath),
              let version = client.toolsVersion
        else { return nil }
        return HostToolchainEvidence(
            selection: "android_sdk",
            path: adbPath,
            version: version,
            build: client.toolsBuild
        )
    }

    static func serverCheck(version: Int?) throws -> ReadinessCheck {
        if let version {
            return try ReadinessCheck.passed(
                serverCode,
                diagnostic: SafeDiagnostic(
                    code: "adb_server_running",
                    message: "The adb server answers on port 5037.",
                    fields: [.init(key: "serverVersion", value: String(version))]
                )
            )
        }
        return try ReadinessCheck(
            code: serverCode,
            status: .blocked,
            diagnostic: SafeDiagnostic(
                code: "adb_server_unavailable",
                message: "The adb server is not running on port 5037.",
                fields: [.init(key: "port", value: "5037")]
            )
        )
    }

    static func clientMatchCheck(
        adbPath: String?,
        client: AndroidADBClientVersion?,
        serverVersion: Int
    ) throws -> ReadinessCheck {
        if adbPath == nil {
            return try ReadinessCheck(
                code: clientMatchCode,
                status: .unknown,
                diagnostic: SafeDiagnostic(
                    code: "adb_client_unresolved",
                    message: "No adb executable is configured, so its version could not be compared with the server's."
                )
            )
        } else if let client {
            if client.protocolVersion == serverVersion {
                return try ReadinessCheck.passed(clientMatchCode)
            } else {
                return try ReadinessCheck(
                    code: clientMatchCode,
                    status: .attention,
                    diagnostic: SafeDiagnostic(
                        code: "adb_server_version_mismatch",
                        message: "The running adb server is not the one this adb belongs to; two adb installs "
                            + "restart each other's server and the phone drops.",
                        fields: [
                            .init(key: "serverVersion", value: String(serverVersion)),
                            .init(key: "clientVersion", value: String(client.protocolVersion)),
                        ]
                    )
                )
            }
        } else {
            return try ReadinessCheck(
                code: clientMatchCode,
                status: .unknown,
                diagnostic: SafeDiagnostic(
                    code: "adb_client_unreadable",
                    message: "The adb version could not be read, so it was not compared with the server's."
                )
            )
        }
    }

    /// Whether the adb server's mDNS runs: QR pairing and finding a device's pairing service need it
    /// (a code plus the device's address keeps working without it).
    static func mdnsCheck(_ mdns: any ADBPairingControlling) async throws -> ReadinessCheck {
        let running: Bool
        do {
            running = try await mdns.isMDNSRunning()
        } catch {
            logger.debug(
                "adb server did not answer host:mdns:check",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            return try ReadinessCheck(
                code: mdnsCode,
                status: .unknown,
                diagnostic: SafeDiagnostic(
                    code: "adb_mdns_unreadable",
                    message: "The adb server's mDNS state could not be read."
                )
            )
        }
        guard running else {
            return try ReadinessCheck(
                code: mdnsCode,
                status: .attention,
                diagnostic: PhysicalDevicePairingDiagnostic.adbMDNSUnavailable.diagnostic(
                    message: "The adb server's mDNS is off: pairing by QR code and finding a phone on the "
                        + "network do not work. Pairing with a code and the phone's address still does."
                )
            )
        }
        return try ReadinessCheck.passed(mdnsCode)
    }

    /// Local Network access of the adb server, by evidence (never a probe): a live network route
    /// passes; a recorded `No route to host` blocks; nothing seen lists no check.
    static let otherProgramServerMessage =
        "The adb server was started by another program without Local Network access. Restart it from Trail "
            + "(other programs that use adb reconnect in about a second)."
    static let trailLostAccessMessage =
        "The adb server Trail started has no Local Network access: Trail lost the permission (a new build), or "
            + "Trail runs from a terminal without the app. Allow Local Network for Trail, or for that terminal app, "
            + "in System Settings."

    static func localNetworkCheck(
        _ evidence: AndroidLocalNetworkEvidence,
        starter: AndroidADBServerStarter? = nil
    ) throws -> ReadinessCheck? {
        switch evidence {
        case .reachable:
            return try ReadinessCheck.passed(localNetworkCode)
        case let .denied(date):
            var fields = [DiagnosticField(key: "observedAt", value: date.formatted(.iso8601))]
            var message = AndroidWirelessPairing.localNetworkMessage
            if let starter {
                fields.append(.init(key: "adbServerStarter", value: starter.rawValue))
                switch starter {
                case .thisTrail:
                    message = trailLostAccessMessage
                case .trailGone, .otherTrail, .otherProgram:
                    message = otherProgramServerMessage
                }
                if starter != .thisTrail { fields.append(.init(key: "fix", value: "adb-server")) }
            }
            return try ReadinessCheck(
                code: localNetworkCode,
                status: .blocked,
                diagnostic: PhysicalDevicePairingDiagnostic.localNetworkDenied.diagnostic(
                    message: message,
                    fields: fields
                )
            )
        case .none:
            return nil
        }
    }

    private func readServerVersion() async -> Int? {
        do {
            return try await serverReader.serverVersion()
        } catch {
            Self.logger.debug(
                "adb server did not answer host:version",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
    }

    private func startServer(adbPath: String) async {
        do {
            let result = try await executor.run(
                AndroidCommand(executable: adbPath, arguments: ["start-server"]),
                timeoutNanoseconds: Self.startServerTimeoutNanoseconds
            )
            if !result.termination.succeeded {
                Self.logger.debug(
                    "adb start-server did not succeed",
                    ["termination": .private("\(result.termination)")]
                )
            }
        } catch {
            Self.logger.debug(
                "adb start-server could not run",
                ["error.type": .type(of: error), "error": .error(error)]
            )
        }
    }

    private func readClientVersion(adbPath: String) async -> AndroidADBClientVersion? {
        do {
            let result = try await executor.run(
                AndroidCommand(executable: adbPath, arguments: ["version"]),
                timeoutNanoseconds: Self.adbVersionTimeoutNanoseconds
            )
            guard result.termination.succeeded,
                  let version = AndroidADBClientVersion.parse(result.standardOutput)
            else {
                Self.logger.debug(
                    "adb version output not understood",
                    ["termination": .private("\(result.termination)")]
                )
                return nil
            }
            return version
        } catch {
            Self.logger.debug(
                "adb version could not run",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
    }
}

private extension Optional {
    func asyncFlatMap<T>(_ transform: (Wrapped) async -> T?) async -> T? {
        guard let self else { return nil }
        return await transform(self)
    }
}

/// What the per-device checks need to run one `shell:` on a usable adb transport.
package protocol AndroidDeviceShellRunning: Sendable {
    func run(adbSerial: String, command: String, timeoutNanoseconds: UInt64) async throws -> String
}

extension ADBServerClient: AndroidDeviceShellRunning {
    package func run(adbSerial: String, command: String, timeoutNanoseconds: UInt64) async throws -> String {
        String(
            decoding: try await shell(
                serial: adbSerial,
                command: command,
                timeoutNanoseconds: timeoutNanoseconds
            ),
            as: UTF8.self
        )
    }
}

/// The Doctor's checks of one physical Android device (A1-f). One `adb shell` round trip reads
/// settings and probes; Trail never turns a setting on or unlocks the phone. The one probe
/// that is not a pure read is `input keyevent 0` (`KEYCODE_UNKNOWN`, no app handles it): it injects
/// input, so a daemon runs it only on a device it owns (`mayProbeInput`); for any other device the
/// script omits it and the input check is `unknown` (`device_not_owned`).
struct AndroidDeviceReadinessChecks: Sendable {
    static let authorizationCode = "adb_authorization"
    static let osVersionCode = "os_version"
    static let inputInjectionCode = "input_injection"
    static let runnerInstalledCode = "runner_installed"
    static let installVerificationCode = "install_verification"
    static let screenLockCode = "screen_lock"
    static let stayAwakeCode = "stay_awake"

    /// The shell has this long per device; devices run in parallel, so the whole probe stays below it.
    static let shellTimeoutNanoseconds: UInt64 = 3_000_000_000

    static let inputMarker = "@@trail-rc-input="
    static let packageMarker = "@@trail-rc-pm="
    static let verifierMarker = "@@trail-verifier="
    static let stayAwakeMarker = "@@trail-stay="
    static let keyguardMarker = "@@trail-keyguard:begin"

    static let runnerPackage = AndroidRunnerLaunchRequest.runnerApplicationID

    /// One script, one round trip. The exit codes are echoed, never inferred from text.
    static let shellScript = script(probeInput: true)

    /// `probeInput` false leaves out the input-injection probe (the device is not this daemon's).
    static func script(probeInput: Bool) -> String {
        [
        probeInput ? "input keyevent 0; echo \"\(inputMarker)$?\";" : "",
        "pm path \(AndroidDeviceUser.deviceScriptFlag) \(runnerPackage) >/dev/null 2>&1; echo \"\(packageMarker)$?\";",
        "echo \"\(verifierMarker)$(settings get global verifier_verify_adb_installs 2>/dev/null)\";",
        "echo \"\(stayAwakeMarker)$(settings get global stay_on_while_plugged_in 2>/dev/null)\";",
        "echo '\(keyguardMarker)';",
        AndroidKeyguardObservation.shellScript,
        ].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static let logger = TrailLogger(.android, "device.doctor")

    let shell: any AndroidDeviceShellRunning
    /// Whether this daemon owns the device, so it may inject the input probe. Nothing is owned by default.
    let mayProbeInput: @Sendable (DeviceID) -> Bool

    init(shell: any AndroidDeviceShellRunning, mayProbeInput: @escaping @Sendable (DeviceID) -> Bool = { _ in false }) {
        self.shell = shell
        self.mayProbeInput = mayProbeInput
    }

    /// One entry per observed device, in the observations' order, devices read in parallel.
    func run(observations: [AndroidPhysicalDeviceObservation]) async throws -> [PhysicalDeviceReadiness] {
        let checksByIndex = await withTaskGroup(of: (Int, [ReadinessCheck]?).self) { group in
            for (index, observation) in observations.enumerated() {
                group.addTask {
                    do {
                        return (index, try await self.checks(for: observation))
                    } catch {
                        Self.logger.debug(
                            "device checks could not be built",
                            ["device": .id(observation.serialNumber), "error.type": .type(of: error), "error": .error(error)]
                        )
                        return (index, nil)
                    }
                }
            }
            var result: [Int: [ReadinessCheck]] = [:]
            for await (index, checks) in group {
                if let checks { result[index] = checks }
            }
            return result
        }
        return observations.enumerated().compactMap { index, observation in
            checksByIndex[index].map {
                PhysicalDeviceReadiness(
                    deviceID: observation.deviceID,
                    name: observation.model ?? observation.serialNumber,
                    checks: $0
                )
            }
        }
    }

    private func checks(for observation: AndroidPhysicalDeviceObservation) async throws -> [ReadinessCheck] {
        guard let route = observation.activeRoute else {
            return try Self.checks(observation: observation, output: nil)
        }
        let probeInput = mayProbeInput(observation.deviceID)
        let output: String?
        do {
            output = try await shell.run(
                adbSerial: route.adbSerial,
                command: Self.script(probeInput: probeInput),
                timeoutNanoseconds: Self.shellTimeoutNanoseconds
            )
        } catch {
            Self.logger.debug(
                "device readiness shell did not answer",
                ["device": .id(observation.serialNumber), "error.type": .type(of: error), "error": .error(error)]
            )
            output = nil
        }
        return try Self.checks(observation: observation, output: output, inputProbed: probeInput)
    }

    /// Pure: the checks for one device. `output` is what `shellScript` printed; nil when it did not
    /// run or did not answer, which leaves the shell checks `unknown`. Without a usable route only
    /// the authorization check (and the OS version, when known) is returned.
    static func checks(
        observation: AndroidPhysicalDeviceObservation,
        output: String?,
        inputProbed: Bool = true
    ) throws -> [ReadinessCheck] {
        var checks = [try authorizationCheck(observation)]
        if let sdkLevel = observation.identity?.sdkLevel {
            checks.append(try osVersionCheck(sdkLevel: sdkLevel))
        }
        guard observation.activeRoute != nil else { return checks }
        guard let output else {
            for code in [inputInjectionCode, runnerInstalledCode, screenLockCode, stayAwakeCode] {
                checks.append(try unknown(code, reason: "adb_shell_unavailable", "The device did not answer the check in time."))
            }
            return checks
        }

        let lines = output.replacingOccurrences(of: "\r", with: "").split(whereSeparator: \.isNewline)
        let inputRC = value(of: inputMarker, in: lines).flatMap(Int.init)
        let packageRC = value(of: packageMarker, in: lines).flatMap(Int.init)
        let verifier = value(of: verifierMarker, in: lines)
        let stayOn = value(of: stayAwakeMarker, in: lines)
        let keyguard = output.range(of: keyguardMarker)
            .flatMap { AndroidKeyguardObservation.parse(String(output[$0.upperBound...])) }

        if inputProbed {
            checks.append(try inputInjectionCheck(returnCode: inputRC))
        } else {
            checks.append(try unknown(
                inputInjectionCode,
                reason: "device_not_owned",
                "The input probe was not run: this Trail does not use the device."
            ))
        }
        checks.append(try runnerInstalledCheck(returnCode: packageRC))
        if packageRC == 1 {
            checks.append(try installVerificationCheck(setting: verifier))
        }
        checks.append(try screenLockCheck(keyguard))
        checks.append(try stayAwakeCheck(setting: stayOn))
        return checks
    }

    // MARK: Checks

    static func authorizationCheck(_ observation: AndroidPhysicalDeviceObservation) throws -> ReadinessCheck {
        if observation.activeRoute != nil {
            return try .passed(authorizationCode)
        }
        return try ReadinessCheck(
            code: authorizationCode,
            status: .blocked,
            diagnostic: observation.diagnostic
                ?? PhysicalDeviceDiagnostic.deviceDisconnected.diagnostic()
        )
    }

    static func osVersionCheck(sdkLevel: Int) throws -> ReadinessCheck {
        let fields = [
            DiagnosticField(key: "sdkLevel", value: String(sdkLevel)),
            DiagnosticField(key: "minimumSdkLevel", value: String(AndroidDeviceDescriptorMapper.minimumSDKLevel)),
        ]
        if sdkLevel >= AndroidDeviceDescriptorMapper.minimumSDKLevel {
            return try .passed(
                osVersionCode,
                diagnostic: SafeDiagnostic(code: "os_version_supported", message: "The Android version is supported.", fields: fields)
            )
        }
        return try ReadinessCheck(
            code: osVersionCode,
            status: .blocked,
            diagnostic: PhysicalDeviceDiagnostic.osVersionUnsupported.diagnostic(fields: fields)
        )
    }

    /// Decided by the exit code of `input`, never by the text of its exception.
    static func inputInjectionCheck(returnCode: Int?) throws -> ReadinessCheck {
        switch returnCode {
        case 0:
            return try .passed(inputInjectionCode)
        case let code?:
            return try ReadinessCheck(
                code: inputInjectionCode,
                status: .blocked,
                diagnostic: PhysicalDeviceDiagnostic.blockedByVendor.diagnostic(fields: [
                    .init(key: "gate", value: "input_injection"),
                    .init(key: "exitCode", value: String(code)),
                ])
            )
        case nil:
            return try unknown(inputInjectionCode, reason: "adb_shell_output_unreadable", "The input probe printed no exit code.")
        }
    }

    static func runnerInstalledCheck(returnCode: Int?) throws -> ReadinessCheck {
        switch returnCode {
        case 0:
            return try .passed(
                runnerInstalledCode,
                diagnostic: SafeDiagnostic(
                    code: "runner_installed",
                    message: "The Trail Helper stays installed between Sessions.",
                    fields: [.init(key: "removeCommand", value: "adb uninstall \(runnerPackage)")]
                )
            )
        case 1:
            return try ReadinessCheck(
                code: runnerInstalledCode,
                status: .attention,
                diagnostic: SafeDiagnostic(
                    code: "runner_not_installed",
                    message: "Installed on the first Session; the phone may ask to confirm."
                )
            )
        default:
            return try unknown(runnerInstalledCode, reason: "adb_shell_output_unreadable", "The Runner probe printed no usable exit code.")
        }
    }

    /// Only asked while the Runner is missing: Play Protect can hold its install (`1` or unset = on).
    static func installVerificationCheck(setting: String?) throws -> ReadinessCheck {
        switch setting {
        case "0":
            return try .passed(installVerificationCode)
        case "1", "null":
            return try ReadinessCheck(
                code: installVerificationCode,
                status: .attention,
                diagnostic: SafeDiagnostic(
                    code: "adb_install_verification_on",
                    message: "The phone verifies apps installed over adb; Play Protect may hold the Runner install.",
                    fields: [.init(key: "setting", value: setting ?? "null")]
                )
            )
        default:
            return try unknown(installVerificationCode, reason: "adb_shell_output_unreadable", "The install verification setting could not be read.")
        }
    }

    static func screenLockCheck(_ keyguard: AndroidKeyguardObservation?) throws -> ReadinessCheck {
        guard let keyguard else {
            return try unknown(screenLockCode, reason: "adb_shell_output_unreadable", "The lock screen state could not be read.")
        }
        if keyguard.lockState == .unlocked {
            return try .passed(screenLockCode)
        }
        return try ReadinessCheck(
            code: screenLockCode,
            status: .attention,
            diagnostic: PhysicalDeviceDiagnostic.requiresUnlock.diagnostic(fields: [
                .init(key: "hint", value: "Unlock the phone; Trail never unlocks it."),
            ])
        )
    }

    /// `stay_on_while_plugged_in` is a bit mask of power sources: `0` is off.
    static func stayAwakeCheck(setting: String?) throws -> ReadinessCheck {
        guard let setting, let mask = Int(setting) else {
            return try unknown(stayAwakeCode, reason: "adb_shell_output_unreadable", "The stay awake setting could not be read.")
        }
        if mask != 0 {
            return try .passed(stayAwakeCode)
        }
        return try ReadinessCheck(
            code: stayAwakeCode,
            status: .attention,
            diagnostic: SafeDiagnostic(
                code: "stay_awake_off",
                message: "The screen turns off while charging and the mirror goes black. Turn on Stay awake in Developer options; Trail never does.",
                fields: [.init(key: "setting", value: "stay_on_while_plugged_in")]
            )
        )
    }

    // MARK: Helpers

    private static func unknown(_ code: String, reason: String, _ message: String) throws -> ReadinessCheck {
        try ReadinessCheck(code: code, status: .unknown, diagnostic: SafeDiagnostic(code: reason, message: message))
    }

    /// The text after `marker` on the first line that starts with it, trimmed; nil when absent or empty.
    private static func value(of marker: String, in lines: [Substring]) -> String? {
        guard let line = lines.first(where: { $0.hasPrefix(marker) }) else { return nil }
        let value = line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
}
