import Foundation
import Synchronization
import Testing
import TrailAndroidADB
import TrailAndroidShared
import TrailRuntime

@testable import TrailAndroidDevice

private struct ServerShape: ADBServerVersionReading {
    let version: Int?

    func serverVersion() async throws -> Int {
        guard let version else { throw ADBServerError.serverUnavailable(port: 5037) }
        return version
    }
}

/// A server that answers only after `start-server` ran, like adb's own client.
private final class StartableServer: ADBServerVersionReading, Sendable {
    let started = Mutex(false)
    let version: Int

    init(version: Int) { self.version = version }

    func start() { started.withLock { $0 = true } }

    func serverVersion() async throws -> Int {
        guard started.withLock({ $0 }) else { throw ADBServerError.serverUnavailable(port: 5037) }
        return version
    }
}

private final class AdbExecutor: AndroidCommandExecuting, Sendable {
    let calls = Mutex<[[String]]>([])
    let versionOutput: String
    let onStartServer: @Sendable () -> Void

    init(versionOutput: String = AdbExecutor.banner(41), onStartServer: @escaping @Sendable () -> Void = {}) {
        self.versionOutput = versionOutput
        self.onStartServer = onStartServer
    }

    static func banner(_ protocolVersion: Int) -> String {
        """
        Android Debug Bridge version 1.0.\(protocolVersion)
        Version 37.0.1-14910828
        Installed as /sdk/platform-tools/adb
        Running on Darwin 27.2.0 (arm64)

        """
    }

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        calls.withLock { $0.append(command.arguments) }
        if command.arguments == ["start-server"] { onStartServer() }
        let output = command.arguments == ["version"] ? versionOutput : ""
        return AndroidCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
    }
}

private func checks(
    server: any ADBServerVersionReading,
    executor: AdbExecutor,
    adbPath: String? = "/sdk/platform-tools/adb",
    claim: @escaping @Sendable () -> Bool = { true }
) -> AndroidHostReadinessChecks {
    AndroidHostReadinessChecks(
        adbPath: adbPath,
        serverReader: server,
        executor: executor,
        claimServerStart: claim
    )
}

@Suite("Android device host readiness checks", .timeLimit(.minutes(1)))
struct AndroidDeviceReadinessProbeTests {
    @Test("A running server with the matching adb passes both checks and names the toolchain")
    func serverAndClientMatch() async throws {
        let executor = AdbExecutor()
        let outcome = try await checks(server: ServerShape(version: 41), executor: executor).run()

        #expect(outcome.serverReachable)
        #expect(outcome.hostChecks.map(\.code) == ["adb_server", "adb_client_match"])
        #expect(outcome.hostChecks.allSatisfy { $0.status == .passed })
        #expect(outcome.hostChecks.first?.diagnostic?.fields == [.init(key: "serverVersion", value: "41")])
        #expect(outcome.toolchain == HostToolchainEvidence(
            selection: "android_sdk",
            path: "/sdk/platform-tools/adb",
            version: "37.0.1",
            build: "14910828"
        ))
        #expect(executor.calls.withLock { $0 } == [["version"]])
    }

    @Test("A server of another adb version is an attention, with both versions")
    func versionMismatch() async throws {
        let outcome = try await checks(
            server: ServerShape(version: 40),
            executor: AdbExecutor()
        ).run()

        let match = try #require(outcome.hostChecks.first { $0.code == "adb_client_match" })
        #expect(outcome.serverReachable)
        #expect(match.status == .attention)
        #expect(match.diagnostic?.code == "adb_server_version_mismatch")
        #expect(match.diagnostic?.fields == [
            .init(key: "serverVersion", value: "40"),
            .init(key: "clientVersion", value: "41"),
        ])
    }

    @Test("A silent server is blocked after one start-server, and the probe never starts it twice")
    func serverOutStartsOnceAndNeverAgain() async throws {
        let executor = AdbExecutor()
        let claimed = Mutex(false)
        let claim: @Sendable () -> Bool = {
            claimed.withLock { already in
                if already { return false }
                already = true
                return true
            }
        }
        let server = ServerShape(version: nil)

        let first = try await checks(server: server, executor: executor, claim: claim).run()
        let second = try await checks(server: server, executor: executor, claim: claim).run()

        #expect(!first.serverReachable)
        #expect(first.hostChecks.map(\.code) == ["adb_server"])
        #expect(first.hostChecks.first?.status == .blocked)
        #expect(first.serverDiagnostic?.code == "adb_server_unavailable")
        #expect(!second.serverReachable)
        #expect(executor.calls.withLock { $0.filter { $0 == ["start-server"] }.count } == 1)
    }

    @Test("When start-server brings the server up, the checks pass")
    func startServerBringsItUp() async throws {
        let server = StartableServer(version: 41)
        let executor = AdbExecutor(onStartServer: { server.start() })
        let outcome = try await checks(server: server, executor: executor).run()

        #expect(outcome.serverReachable)
        #expect(outcome.hostChecks.first?.status == .passed)
        #expect(executor.calls.withLock { $0.first } == ["start-server"])
    }

    @Test("A reachable server is never asked to start")
    func reachableServerIsLeftAlone() async throws {
        let executor = AdbExecutor()
        _ = try await checks(
            server: ServerShape(version: 41),
            executor: executor,
            claim: {
                Issue.record("start-server must not be claimed while the server answers")
                return true
            }
        ).run()
        #expect(!executor.calls.withLock { $0 }.contains(["start-server"]))
    }

    @Test("Without a resolved adb the server is read by socket alone and the client match is unknown")
    func withoutAdbPath() async throws {
        let executor = AdbExecutor()
        let outcome = try await checks(
            server: ServerShape(version: 41),
            executor: executor,
            adbPath: nil
        ).run()

        let match = try #require(outcome.hostChecks.first { $0.code == "adb_client_match" })
        #expect(match.status == .unknown)
        #expect(match.diagnostic?.code == "adb_client_unresolved")
        #expect(outcome.toolchain == nil)
        #expect(executor.calls.withLock { $0 }.isEmpty)
    }

    @Test("An adb version that cannot be read is unknown, not a mismatch")
    func unreadableAdbVersion() async throws {
        let outcome = try await checks(
            server: ServerShape(version: 41),
            executor: AdbExecutor(versionOutput: "garbage\n")
        ).run()

        let match = try #require(outcome.hostChecks.first { $0.code == "adb_client_match" })
        #expect(match.status == .unknown)
        #expect(match.diagnostic?.code == "adb_client_unreadable")
        #expect(outcome.toolchain == nil)
    }

    @Test("adb version output parses into protocol version and platform-tools version")
    func parsesBanner() {
        let version = AndroidADBClientVersion.parse(AdbExecutor.banner(41))
        #expect(version == AndroidADBClientVersion(
            protocolVersion: 41,
            toolsVersion: "37.0.1",
            toolsBuild: "14910828"
        ))
        #expect(AndroidADBClientVersion.parse("Android Debug Bridge version 1.0.39\n")?.toolsVersion == nil)
        #expect(AndroidADBClientVersion.parse("") == nil)
    }
}

// MARK: - Per-device checks (A1-f, D2)

private let readinessMoto = AndroidDeviceIdentity(
    serialNumber: "TESTSERIAL01",
    manufacturer: "motorola",
    model: "moto g54 5G",
    releaseVersion: "15",
    sdkLevel: 35
)

private func observation(
    _ listing: String,
    identities: [String: AndroidDeviceIdentity] = [:]
) throws -> AndroidPhysicalDeviceObservation {
    try #require(
        AndroidPhysicalDeviceInventory.observe(
            entries: ADBDeviceListParser.parse(listing),
            identities: identities
        ).first
    )
}

private func usableMoto(sdkLevel: Int = 35) throws -> AndroidPhysicalDeviceObservation {
    let identity = AndroidDeviceIdentity(
        serialNumber: "TESTSERIAL01",
        manufacturer: "motorola",
        model: "moto g54 5G",
        releaseVersion: "15",
        sdkLevel: sdkLevel
    )
    return try observation(
        "TESTSERIAL01 device usb:1245184X model:moto_g54_5G transport_id:55",
        identities: ["TESTSERIAL01": identity]
    )
}

/// What `AndroidDeviceReadinessChecks.shellScript` prints on a healthy, unlocked phone with the
/// Runner installed and Stay awake on.
private func shellOutput(
    input: String = "0",
    pm: String = "0",
    verifier: String = "0",
    stay: String = "7",
    keyguardShowing: Bool = false
) -> String {
    """
    \(AndroidDeviceReadinessChecks.inputMarker)\(input)
    \(AndroidDeviceReadinessChecks.packageMarker)\(pm)
    \(AndroidDeviceReadinessChecks.verifierMarker)\(verifier)
    \(AndroidDeviceReadinessChecks.stayAwakeMarker)\(stay)
    \(AndroidDeviceReadinessChecks.keyguardMarker)
      isKeyguardShowing=\(keyguardShowing)
      Local User 0 (current): deviceLocked=\(keyguardShowing ? 1 : 0)
    \(AndroidKeyguardObservation.screenMarker)
      mWakefulness=Awake

    """
}

private func status(_ code: String, in checks: [ReadinessCheck]) -> ReadinessCheckStatus? {
    checks.first { $0.code == code }?.status
}

private func check(_ code: String, in checks: [ReadinessCheck]) -> ReadinessCheck? {
    checks.first { $0.code == code }
}

private final class ShellStub: AndroidDeviceShellRunning, Sendable {
    struct Call: Sendable, Hashable {
        let adbSerial: String
        let command: String
        let timeoutNanoseconds: UInt64
    }

    let calls = Mutex<[Call]>([])
    let reply: @Sendable (String) throws -> String

    init(reply: @escaping @Sendable (String) throws -> String) { self.reply = reply }

    func run(adbSerial: String, command: String, timeoutNanoseconds: UInt64) async throws -> String {
        calls.withLock { $0.append(Call(adbSerial: adbSerial, command: command, timeoutNanoseconds: timeoutNanoseconds)) }
        return try reply(adbSerial)
    }
}

@Suite("Android device per-device readiness checks", .timeLimit(.minutes(1)))
struct AndroidDeviceDeviceReadinessChecksTests {
    @Test("A healthy phone passes every check, in the plan's order")
    func healthyPhone() throws {
        let checks = try AndroidDeviceReadinessChecks.checks(
            observation: usableMoto(),
            output: shellOutput()
        )
        #expect(checks.map(\.code) == [
            "adb_authorization", "os_version", "input_injection", "runner_installed", "screen_lock", "stay_awake",
        ])
        #expect(checks.allSatisfy { $0.status == .passed })
        let runner = try #require(check("runner_installed", in: checks))
        #expect(runner.diagnostic?.fields == [.init(key: "removeCommand", value: "adb uninstall app.vivaz.trail.runner")])
    }

    @Test("input keyevent with a non-zero exit code is the manufacturer gate, decided by the code alone")
    func inputInjectionBlocked() throws {
        let checks = try AndroidDeviceReadinessChecks.checks(
            observation: usableMoto(),
            output: shellOutput(input: "255")
        )
        let input = try #require(check("input_injection", in: checks))
        #expect(input.status == .blocked)
        #expect(input.diagnostic?.code == "blocked_by_oem")
        #expect(input.diagnostic?.fields.contains(.init(key: "gate", value: "input_injection")) == true)
    }

    @Test("A missing Runner with install verification on is two attentions; verification off passes")
    func runnerMissing() throws {
        let verified = try AndroidDeviceReadinessChecks.checks(
            observation: usableMoto(),
            output: shellOutput(pm: "1", verifier: "1")
        )
        #expect(status("runner_installed", in: verified) == .attention)
        #expect(check("runner_installed", in: verified)?.diagnostic?.code == "runner_not_installed")
        #expect(status("install_verification", in: verified) == .attention)
        #expect(check("install_verification", in: verified)?.diagnostic?.code == "adb_install_verification_on")

        let unset = try AndroidDeviceReadinessChecks.checks(
            observation: usableMoto(),
            output: shellOutput(pm: "1", verifier: "null")
        )
        #expect(status("install_verification", in: unset) == .attention)

        let off = try AndroidDeviceReadinessChecks.checks(
            observation: usableMoto(),
            output: shellOutput(pm: "1", verifier: "0")
        )
        #expect(status("install_verification", in: off) == .passed)
    }

    @Test("Install verification is not asked while the Runner is installed")
    func verificationSkippedWhenInstalled() throws {
        let checks = try AndroidDeviceReadinessChecks.checks(
            observation: usableMoto(),
            output: shellOutput(pm: "0", verifier: "1")
        )
        #expect(check("install_verification", in: checks) == nil)
    }

    @Test("A locked phone is an attention that says Trail never unlocks it")
    func lockedPhone() throws {
        let checks = try AndroidDeviceReadinessChecks.checks(
            observation: usableMoto(),
            output: shellOutput(keyguardShowing: true)
        )
        let lock = try #require(check("screen_lock", in: checks))
        #expect(lock.status == .attention)
        #expect(lock.diagnostic?.code == "requires_unlock")
    }

    @Test("Stay awake 0 is an attention; any power source bit passes")
    func stayAwake() throws {
        let off = try AndroidDeviceReadinessChecks.checks(observation: usableMoto(), output: shellOutput(stay: "0"))
        #expect(status("stay_awake", in: off) == .attention)
        #expect(check("stay_awake", in: off)?.diagnostic?.code == "stay_awake_off")

        let usb = try AndroidDeviceReadinessChecks.checks(observation: usableMoto(), output: shellOutput(stay: "2"))
        #expect(status("stay_awake", in: usb) == .passed)
    }

    @Test("Truncated output leaves the unread checks unknown, never passed")
    func truncatedOutput() throws {
        let checks = try AndroidDeviceReadinessChecks.checks(
            observation: usableMoto(),
            output: "\(AndroidDeviceReadinessChecks.inputMarker)0\n"
        )
        #expect(status("input_injection", in: checks) == .passed)
        #expect(status("runner_installed", in: checks) == .unknown)
        #expect(status("screen_lock", in: checks) == .unknown)
        #expect(status("stay_awake", in: checks) == .unknown)
        #expect(check("stay_awake", in: checks)?.diagnostic?.code == "adb_shell_output_unreadable")
    }

    @Test("A shell that did not answer leaves the shell checks unknown, and authorization and OS still read")
    func shellDidNotAnswer() throws {
        let checks = try AndroidDeviceReadinessChecks.checks(observation: usableMoto(), output: nil)
        #expect(status("adb_authorization", in: checks) == .passed)
        #expect(status("os_version", in: checks) == .passed)
        for code in ["input_injection", "runner_installed", "screen_lock", "stay_awake"] {
            #expect(status(code, in: checks) == .unknown)
            #expect(check(code, in: checks)?.diagnostic?.code == "adb_shell_unavailable")
        }
    }

    @Test("An Android older than the Runner is blocked with the levels")
    func oldAndroid() throws {
        let checks = try AndroidDeviceReadinessChecks.checks(
            observation: usableMoto(sdkLevel: 25),
            output: shellOutput()
        )
        let os = try #require(check("os_version", in: checks))
        #expect(os.status == .blocked)
        #expect(os.diagnostic?.code == "os_version_unsupported")
        #expect(os.diagnostic?.fields == [
            .init(key: "sdkLevel", value: "25"),
            .init(key: "minimumSdkLevel", value: "26"),
        ])
    }

    @Test("An unauthorized phone is blocked as untrusted and gets no shell checks")
    func unauthorized() throws {
        let checks = try AndroidDeviceReadinessChecks.checks(
            observation: observation("TESTSERIAL01 unauthorized usb:1245184X transport_id:44"),
            output: nil
        )
        #expect(checks.map(\.code) == ["adb_authorization"])
        let authorization = try #require(checks.first)
        #expect(authorization.status == .blocked)
        #expect(authorization.diagnostic?.code == "device_untrusted")
        #expect(authorization.diagnostic?.fields == [.init(key: "adbState", value: "unauthorized")])
    }

    @Test("No permissions on the USB node is untrusted with its own adbState")
    func noPermissions() throws {
        let checks = try AndroidDeviceReadinessChecks.checks(
            observation: observation("TESTSERIAL01 no permissions (user in plugdev group; are your udev rules wrong?); see [https://developer.android.com/studio/run/device.html#setting-up] usb:1245184X transport_id:44"),
            output: nil
        )
        #expect(checks.first?.diagnostic?.code == "device_untrusted")
        #expect(checks.first?.diagnostic?.fields == [.init(key: "adbState", value: "no_permissions")])
    }

    @Test("The runner reads each usable device once, on its active adb serial, with the 3 s deadline")
    func runnerUsesOneShellPerDevice() async throws {
        let stub = ShellStub { _ in shellOutput() }
        let readiness = try await AndroidDeviceReadinessChecks(shell: stub, mayProbeInput: { _ in true })
            .run(observations: [usableMoto()])

        let calls = stub.calls.withLock { $0 }
        #expect(calls.count == 1)
        #expect(calls.first?.adbSerial == "TESTSERIAL01")
        #expect(calls.first?.command == AndroidDeviceReadinessChecks.shellScript)
        #expect(calls.first?.timeoutNanoseconds == 3_000_000_000)
        #expect(readiness.map(\.name) == ["moto g54 5G"])
        #expect(readiness.first?.deviceID.rawValue == "android-device:TESTSERIAL01")
        #expect(readiness.first?.checks.allSatisfy { $0.status == .passed } == true)
    }

    @Test("A device this Trail does not own gets no input probe: the script omits it and the check is unknown")
    func unownedDeviceIsNotProbed() async throws {
        let stub = ShellStub { _ in shellOutput() }
        let readiness = try await AndroidDeviceReadinessChecks(shell: stub, mayProbeInput: { _ in false })
            .run(observations: [usableMoto()])
        let calls = stub.calls.withLock { $0 }
        #expect(calls.first?.command == AndroidDeviceReadinessChecks.script(probeInput: false))
        #expect(calls.first?.command.contains("input keyevent") == false)
        let checks = try #require(readiness.first?.checks)
        #expect(status("input_injection", in: checks) == .unknown)
        #expect(checks.first { $0.code == "input_injection" }?.diagnostic?.code == "device_not_owned")
        #expect(status("runner_installed", in: checks) == .passed)
    }

    @Test("A shell that throws is logged and leaves that device's shell checks unknown")
    func runnerSurvivesTimeout() async throws {
        let stub = ShellStub { _ in throw ADBServerError.serverUnavailable(port: 5037) }
        let readiness = try await AndroidDeviceReadinessChecks(shell: stub, mayProbeInput: { _ in true })
            .run(observations: [usableMoto()])
        let checks = try #require(readiness.first?.checks)
        #expect(status("adb_authorization", in: checks) == .passed)
        #expect(status("input_injection", in: checks) == .unknown)
    }

    @Test("Two devices are read in parallel, each on its own route, and keep their order")
    func twoDevicesInParallel() async throws {
        let second = AndroidDeviceIdentity(
            serialNumber: "R5CT123ABC",
            manufacturer: "samsung",
            model: "SM-S921B",
            releaseVersion: "14",
            sdkLevel: 34
        )
        let observations = try AndroidPhysicalDeviceInventory.observe(
            entries: ADBDeviceListParser.parse("""
            R5CT123ABC device usb:2 model:SM_S921B transport_id:2
            TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:1
            """),
            identities: ["TESTSERIAL01": readinessMoto, "R5CT123ABC": second]
        )
        #expect(observations.count == 2)
        // The second one's Xiaomi-style gate: only it fails the input probe.
        let stub = ShellStub { serial in
            serial == "R5CT123ABC" ? shellOutput(input: "255") : shellOutput()
        }
        let readiness = try await AndroidDeviceReadinessChecks(shell: stub, mayProbeInput: { _ in true })
            .run(observations: observations)

        #expect(readiness.map(\.deviceID.rawValue) == observations.map(\.deviceID.rawValue))
        #expect(Set(stub.calls.withLock { $0.map(\.adbSerial) }) == ["TESTSERIAL01", "R5CT123ABC"])
        for device in readiness {
            let blocked = status("input_injection", in: device.checks) == .blocked
            #expect(blocked == (device.deviceID.rawValue == "android-device:R5CT123ABC"))
        }
    }

    @Test("The device shell script is one script with every marker and the keyguard probe")
    func scriptShape() {
        let script = AndroidDeviceReadinessChecks.shellScript
        for marker in [
            "input keyevent 0", "@@trail-rc-input=", "pm path \(AndroidDeviceUser.deviceScriptFlag) app.vivaz.trail.runner", "@@trail-rc-pm=",
            "verifier_verify_adb_installs", "stay_on_while_plugged_in", "@@trail-keyguard:begin",
            AndroidKeyguardObservation.shellScript,
        ] {
            #expect(script.contains(marker))
        }
    }
}

private struct MDNSReader: ADBPairingControlling {
    let running: Result<Bool, ADBServerError>

    func isMDNSRunning() async throws -> Bool { try running.get() }
    func pair(address: ADBHostAddress, secret: ADBPairingSecret) async throws -> ADBPairOutcome {
        throw ADBServerError.protocolViolation(detail: "unused")
    }

    func connect(address: ADBHostAddress) async throws -> ADBConnectOutcome {
        throw ADBServerError.protocolViolation(detail: "unused")
    }

    func disconnect(address: ADBHostAddress) async throws -> ADBDisconnectOutcome {
        throw ADBServerError.protocolViolation(detail: "unused")
    }

    func disconnect(target: String) async throws -> ADBDisconnectOutcome {
        throw ADBServerError.protocolViolation(detail: "unused")
    }

    func mdnsServices() async throws -> [ADBMDNSService] { [] }
}

@Suite("Android device host readiness: adb mDNS", .timeLimit(.minutes(1)))
struct AndroidDeviceMDNSReadinessTests {
    @Test("A server with mDNS passes adb_mdns")
    func mdnsRunning() async throws {
        let check = try await AndroidHostReadinessChecks.mdnsCheck(MDNSReader(running: .success(true)))
        #expect(check.code == "adb_mdns")
        #expect(check.status == .passed)
    }

    @Test("A server without mDNS is an attention: QR pairing does not work, a code does")
    func mdnsOff() async throws {
        let check = try await AndroidHostReadinessChecks.mdnsCheck(MDNSReader(running: .success(false)))
        #expect(check.status == .attention)
        #expect(check.diagnostic?.code == "adb_mdns_unavailable")
    }

    @Test("An mDNS state that cannot be read is unknown, never a guess")
    func mdnsUnreadable() async throws {
        let check = try await AndroidHostReadinessChecks.mdnsCheck(
            MDNSReader(running: .failure(.timedOut(service: "host:mdns:check")))
        )
        #expect(check.status == .unknown)
        #expect(check.diagnostic?.code == "adb_mdns_unreadable")
    }

    @Test("The host checks add adb_mdns after the client match when a reader is given")
    func hostChecksIncludeMDNS() async throws {
        var checks = AndroidHostReadinessChecks(
            adbPath: nil,
            serverReader: FixedServer(version: 41),
            executor: NoopExecutor(),
            claimServerStart: { false }
        )
        checks.mdns = MDNSReader(running: .success(true))
        let outcome = try await checks.run()
        #expect(outcome.hostChecks.map(\.code) == ["adb_server", "adb_client_match", "adb_mdns"])
    }
}

@Suite("Android device host readiness: Local Network", .timeLimit(.minutes(1)))
struct AndroidDeviceLocalNetworkReadinessTests {
    private func run(_ evidence: AndroidLocalNetworkEvidence) async throws -> [ReadinessCheck] {
        var checks = AndroidHostReadinessChecks(
            adbPath: nil,
            serverReader: FixedServer(version: 41),
            executor: NoopExecutor(),
            claimServerStart: { false }
        )
        checks.localNetwork = { evidence }
        return try await checks.run().hostChecks
    }

    @Test("A live network route passes adb_local_network")
    func localNetworkCheckPassesWithNetworkRoute() async throws {
        let checks = try await run(.reachable)
        let check = try #require(checks.first { $0.code == "adb_local_network" })
        #expect(check.status == .passed)
    }

    @Test("A recorded No route to host blocks adb_local_network with when it was seen")
    func localNetworkCheckBlocksAfterDenial() async throws {
        let seen = Date(timeIntervalSince1970: 1_800_000_000)
        let checks = try await run(.denied(seen))
        let check = try #require(checks.first { $0.code == "adb_local_network" })
        #expect(check.status == .blocked)
        #expect(check.diagnostic?.code == "adb_local_network_denied")
        #expect(check.diagnostic?.message.contains("Local Network") == true)
        #expect(check.diagnostic?.fields.first { $0.key == "observedAt" }?.value == seen.formatted(.iso8601))
    }

    @Test("Without evidence the check is not listed")
    func localNetworkCheckAbsentWithoutEvidence() async throws {
        let checks = try await run(.none)
        #expect(!checks.contains { $0.code == "adb_local_network" })
    }
}

private struct FixedServer: ADBServerVersionReading {
    let version: Int
    func serverVersion() async throws -> Int { version }
}

private struct NoopExecutor: AndroidCommandExecuting {
    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        AndroidCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }
}

@Suite("Android host readiness: adb server starter (D6)", .timeLimit(.minutes(1)))
struct AndroidHostReadinessServerStarterTests {
    private static let denied = AndroidLocalNetworkEvidence.denied(Date(timeIntervalSince1970: 1_800_000_000))

    private func fields(_ check: ReadinessCheck?) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (check?.diagnostic?.fields ?? []).map { ($0.key, $0.value) })
    }

    @Test("A denial by a server another program started offers the adb-server fix and names that program")
    func otherProgram() throws {
        for starter in [AndroidADBServerStarter.otherProgram, .otherTrail, .trailGone] {
            let check = try AndroidHostReadinessChecks.localNetworkCheck(Self.denied, starter: starter)
            #expect(check?.status == .blocked)
            #expect(fields(check)["adbServerStarter"] == starter.rawValue)
            #expect(fields(check)["fix"] == "adb-server")
            #expect(check?.diagnostic?.message == AndroidHostReadinessChecks.otherProgramServerMessage)
        }
    }

    @Test("A denial of Trail's own server offers no fix: Trail lost the permission")
    func thisTrail() throws {
        let check = try AndroidHostReadinessChecks.localNetworkCheck(Self.denied, starter: .thisTrail)
        #expect(fields(check)["adbServerStarter"] == "this_trail")
        #expect(fields(check)["fix"] == nil)
        #expect(check?.diagnostic?.message == AndroidHostReadinessChecks.trailLostAccessMessage)
    }

    @Test("Without a starter the denial keeps the plain message and no fix")
    func noStarter() throws {
        let check = try AndroidHostReadinessChecks.localNetworkCheck(Self.denied)
        #expect(fields(check)["adbServerStarter"] == nil)
        #expect(fields(check)["fix"] == nil)
    }

    @Test("run asks for the starter only on a denial")
    func runReadsStarterOnDenial() async throws {
        let asked = Mutex(0)
        var host = AndroidHostReadinessChecks(
            adbPath: "/sdk/platform-tools/adb",
            serverReader: ServerShape(version: 41),
            executor: AdbExecutor(),
            claimServerStart: { true }
        )
        host.adbServerStarter = { asked.withLock { $0 += 1 }; return .otherProgram }

        host.localNetwork = { .reachable }
        _ = try await host.run()
        #expect(asked.withLock { $0 } == 0)

        host.localNetwork = { Self.denied }
        let outcome = try await host.run()
        #expect(asked.withLock { $0 } == 1)
        let check = outcome.hostChecks.first { $0.code == AndroidHostReadinessChecks.localNetworkCode }
        #expect(fields(check)["fix"] == "adb-server")
    }

    @Test("The start is recorded only after Trail's own start-server brought the server up")
    func recordsOnlyAfterTrailStart() async throws {
        let recorded = Mutex(0)
        let record: @Sendable (Date) async -> Void = { _ in recorded.withLock { $0 += 1 } }

        // Server answers on its own: Trail did not start it.
        var host = AndroidHostReadinessChecks(
            adbPath: "/sdk/platform-tools/adb", serverReader: ServerShape(version: 41),
            executor: AdbExecutor(), claimServerStart: { true }
        )
        host.recordServerStart = record
        _ = try await host.run()
        #expect(recorded.withLock { $0 } == 0)

        // Server stays down after start-server: nothing to record.
        host = AndroidHostReadinessChecks(
            adbPath: "/sdk/platform-tools/adb", serverReader: ServerShape(version: nil),
            executor: AdbExecutor(), claimServerStart: { true }
        )
        host.recordServerStart = record
        _ = try await host.run()
        #expect(recorded.withLock { $0 } == 0)

        // start-server brings it up: recorded once.
        let server = StartableServer(version: 41)
        host = AndroidHostReadinessChecks(
            adbPath: "/sdk/platform-tools/adb", serverReader: server,
            executor: AdbExecutor(onStartServer: { server.start() }), claimServerStart: { true }
        )
        host.recordServerStart = record
        _ = try await host.run()
        #expect(recorded.withLock { $0 } == 1)
    }
}
