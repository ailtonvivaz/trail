import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport

@testable import TrailIOSDevice

/// Opens a remote-AX channel that answers the handshake only once `answers()` is true (the daemon was killed).
private struct GatedOpener: IOSDeviceRemoteAXOpening {
    let answers: @Sendable () -> Bool

    func openRemoteAX(timeout: Duration) async throws -> any IOSDeviceByteTransport {
        let open = answers()
        return FakeByteTransport { message in
            open ? (RemoteAXScripts.handshake(message) ?? []) : []
        }
    }
}

private final class CountingOpener: IOSDeviceRemoteAXOpening, Sendable {
    let opens = Mutex(0)

    func openRemoteAX(timeout: Duration) async throws -> any IOSDeviceByteTransport {
        opens.withLock { $0 += 1 }
        return FakeByteTransport { message in RemoteAXScripts.handshake(message) ?? [] }
    }
}

@Suite("Physical iOS device accessibility service restart", .timeLimit(.minutes(1)))
struct IOSDeviceAccessibilityRestartTests {
    private static let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008110-001234567890401E")
    private static let daemon = IOSDeviceProcess(pid: 77, executable: "file:///usr/libexec/axauditd")
    private static let others = [
        IOSDeviceProcess(pid: 1, executable: "file:///sbin/launchd"),
        IOSDeviceProcess(pid: 78, executable: "file:///usr/libexec/axauditd-helper"),
        IOSDeviceProcess(pid: 79, executable: nil),
    ]

    private final class Rig: Sendable {
        let services: FakeIOSDeviceServices
        let clock = FakeRuntimeClock()
        final class Asked: Sendable {
            let effects = Mutex<[ConfirmableEffect]>([])
        }
        let asked = Asked()
        var confirmed: [ConfirmableEffect] { asked.effects.withLock { $0 } }
        let restart: IOSDeviceAccessibilityServiceRestart

        init(processes: [IOSDeviceProcess], recoversAfterKill: Bool, refuseConfirmation: Bool = false) {
            let services = FakeIOSDeviceServices(.init(processes: processes))
            self.services = services
            let session = IOSDeviceRemoteAXSession(
                opener: GatedOpener(answers: {
                    recoversAfterKill && services.calls.contains { if case .signal = $0 { true } else { false } }
                }),
                deviceID: IOSDeviceAccessibilityRestartTests.deviceID,
                probeTimeout: .milliseconds(30))
            let asked = asked
            restart = IOSDeviceAccessibilityServiceRestart(
                services: services, remoteAX: session, clock: clock, deviceID: IOSDeviceAccessibilityRestartTests.deviceID,
                confirm: { request in
                    asked.effects.withLock { $0.append(request.effect) }
                    if refuseConfirmation { throw TrailError.confirmationRequired(request) }
                },
                generationAlive: { true })
        }

        /// Runs the restart while a pump moves the fake clock past each poll sleep.
        func run() async throws -> IOSDeviceAccessibilityRestartResult {
            let clock = clock
            let pump = Task {
                while !Task.isCancelled {
                    if clock.pendingSleeps > 0 { clock.advance(by: 250_000_000) }
                    try? await Task.sleep(for: .milliseconds(2))
                }
            }
            defer { pump.cancel() }
            return try await restart.restart()
        }

        var signals: [FakeIOSDeviceServices.Call] {
            services.calls.filter { if case .signal = $0 { true } else { false } }
        }
    }

    @Test("Kills only axauditd with SIGKILL and observes the service answer again")
    func happyPath() async throws {
        let rig = Rig(processes: Self.others + [Self.daemon], recoversAfterKill: true)
        let result = try await rig.run()
        #expect(result.recovered)
        #expect(result.elapsedMilliseconds >= 250)
        #expect(rig.signals == [.signal(pid: 77, signal: .kill)])
        #expect(rig.confirmed == [.accessibilityServiceRestart])
    }

    @Test("No daemon in the process list: typed error, nothing killed")
    func noDaemon() async throws {
        let rig = Rig(processes: Self.others, recoversAfterKill: true)
        do {
            _ = try await rig.run()
            Issue.record("Expected capability_unavailable")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details.contains { $0.key == "reason" && $0.value == "accessibility_daemon_not_found" })
        }
        #expect(rig.signals.isEmpty)
    }

    @Test("More than one daemon: refuses to guess, nothing killed")
    func ambiguousDaemon() async throws {
        let twin = IOSDeviceProcess(pid: 99, executable: "file:///usr/libexec/axauditd")
        let rig = Rig(processes: [Self.daemon, twin], recoversAfterKill: true)
        do {
            _ = try await rig.run()
            Issue.record("Expected capability_unavailable")
        } catch let error as TrailError {
            #expect(error.details.contains { $0.key == "reason" && $0.value == "accessibility_daemon_ambiguous" })
        }
        #expect(rig.signals.isEmpty)
    }

    @Test("A service that never answers within 5 s of the clock is recovered=false")
    func neverRecovers() async throws {
        let rig = Rig(processes: [Self.daemon], recoversAfterKill: false)
        let result = try await rig.run()
        #expect(result.recovered == false)
        #expect(result.elapsedMilliseconds >= 5000)
        #expect(result.elapsedMilliseconds <= 5000, "the recovery deadline must include the final handshake probe")
        #expect(rig.signals == [.signal(pid: 77, signal: .kill)])
    }

    @Test("Confirmation refused: nothing is listed or killed")
    func confirmationRefused() async throws {
        let rig = Rig(processes: [Self.daemon], recoversAfterKill: true, refuseConfirmation: true)
        do {
            _ = try await rig.run()
            Issue.record("Expected confirmation_required")
        } catch let error as TrailError {
            #expect(error.code == .confirmationRequired)
            #expect(error.details.contains { $0.key == "effect" && $0.value == "accessibility.service.restart" })
        }
        #expect(rig.services.calls.isEmpty)
    }

    @Test("Only an executable whose last path component is axauditd counts")
    func daemonMatchIsStructural() {
        #expect(IOSDeviceAccessibilityServiceRestart.isDaemon("file:///usr/libexec/axauditd"))
        #expect(IOSDeviceAccessibilityServiceRestart.isDaemon("/usr/libexec/axauditd"))
        #expect(!IOSDeviceAccessibilityServiceRestart.isDaemon("/usr/libexec/axauditd-helper"))
        #expect(!IOSDeviceAccessibilityServiceRestart.isDaemon("/usr/libexec/axauditd/other"))
        #expect(!IOSDeviceAccessibilityServiceRestart.isDaemon(nil))
    }

    @Test("A zero or negative remaining recovery budget does not open a probe connection")
    func expiredProbeBudget() async {
        let opener = CountingOpener()
        let session = IOSDeviceRemoteAXSession(opener: opener, deviceID: Self.deviceID)
        #expect(await !session.serviceResponds(timeout: .zero))
        #expect(await !session.serviceResponds(timeout: .seconds(-1)))
        #expect(opener.opens.withLock { $0 } == 0)
        await session.shutdown()
    }
}
