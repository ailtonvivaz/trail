import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailIOSDevice

private let udid = "00008150-001A2B3C4D5E6F70"
private let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: udid)
private let appURL = URL(fileURLWithPath: "/tmp/ExampleApp.app")
private let ipaURL = URL(fileURLWithPath: "/tmp/ExampleApp.ipa")

/// A host installer that answers what the test scripts and records what it was asked.
private final class FakeHostInstaller: IOSDeviceHostInstalling, Sendable {
    enum Outcome: Sendable {
        case installed
        case unavailable
        case failed(IOSDeviceHostInstallFailure)
        case interrupted(IOSDeviceHostInstallInterruption)
        case cancelledBeforeStart
        case unexpected
        case lookupTimedOut
    }

    struct Request: Sendable, Hashable {
        let url: URL
        let udid: String
    }

    private let state: Mutex<(requests: [Request], outcome: Outcome)>

    init(_ outcome: Outcome) { state = Mutex(([], outcome)) }

    var requests: [Request] { state.withLock { $0.requests } }

    func set(_ outcome: Outcome) { state.withLock { $0.outcome = outcome } }

    func install(at artifactURL: URL, deviceUDID: String) async throws -> IOSDeviceHostInstallResult {
        let outcome = state.withLock { state -> Outcome in
            state.requests.append(Request(url: artifactURL, udid: deviceUDID))
            return state.outcome
        }
        switch outcome {
        case .installed: return .installed
        case .unavailable: return .unavailable
        case let .failed(failure): return .failed(failure)
        case let .interrupted(kind): throw kind
        case .cancelledBeforeStart: throw CancellationError()
        case .unexpected: throw TrailError(code: .internal, message: "The subprocess could not be executed.")
        case .lookupTimedOut: throw TrailError(code: .timeout, message: "No answer.", retryable: true)
        }
    }
}

private struct Harness {
    let fake: FakeIOSDeviceServices
    let host: FakeHostInstaller
    let book = IOSDeviceInstalledArtifactBook()
    let provider: IOSDeviceApplicationProvider

    init(
        host outcome: FakeHostInstaller.Outcome,
        script: FakeIOSDeviceServices.Script = .init(),
        withHost: Bool = true,
        platforms: [String] = ["iPhoneOS"]
    ) {
        fake = FakeIOSDeviceServices(script)
        host = FakeHostInstaller(outcome)
        let policy = IOSDeviceApplicationPolicy(
            isUnderTest: { _ in true },
            confirm: { _ in },
            willTerminate: { _ in }
        )
        provider = IOSDeviceApplicationProvider(
            services: fake,
            deviceID: deviceID,
            udid: udid,
            policy: policy,
            book: book,
            pause: { _ in },
            readArtifact: { _ in
                IOSDeviceArtifactInfo(
                    artifact: ProvisioningArtifact(profileData: nil, supportedPlatforms: platforms),
                    bundleIdentifier: "com.example.app",
                    sha256: nil
                )
            },
            hostInstaller: withHost ? host : nil
        )
    }
}

private func failure(json: String? = nil, stderr: String = "") -> FakeHostInstaller.Outcome {
    .failed(IOSDeviceHostInstallFailure(
        termination: "exited(1)", outputJSON: json.map { Data($0.utf8) }, standardError: stderr
    ))
}

private func thrownError<Value>(_ body: () async throws -> Value) async -> (any Error)? {
    do {
        _ = try await body()
        return nil
    } catch {
        return error
    }
}

private func reason(of error: (any Error)?) -> String? {
    (error as? TrailError)?.details.first { $0.key == "reason" }?.value
}

@Suite("Installing on a physical iPhone through the host's CoreDevice tooling")
struct IOSDeviceHostInstallTests {
    @Test("It installs a .app folder and an .ipa file through the host tool, by UDID, and not through the device services",
          arguments: [appURL, ipaURL])
    func usesHostTool(url: URL) async throws {
        let harness = Harness(host: .installed)
        let installed = try await harness.provider.installApplication(at: url)
        #expect(installed == "com.example.app")
        #expect(harness.host.requests == [.init(url: url, udid: udid)])
        #expect(harness.fake.calls.isEmpty)
    }

    @Test("Without the host tool it installs through the device services, as before")
    func currentPathWhenAbsent() async throws {
        let harness = Harness(host: .unavailable)
        _ = try await harness.provider.installApplication(at: appURL)
        #expect(harness.host.requests.count == 1)
        #expect(harness.fake.calls == [.install(appURL)])

        let bare = Harness(host: .installed, withHost: false)
        _ = try await bare.provider.installApplication(at: appURL)
        #expect(bare.host.requests.isEmpty)
        #expect(bare.fake.calls == [.install(appURL)])
    }

    @Test("A host tool failure ends the install: the device services are never tried after it")
    func noSecondAttempt() async throws {
        let harness = Harness(host: failure(stderr: "something went wrong"))
        let thrown = await thrownError { try await harness.provider.installApplication(at: appURL) }
        #expect((thrown as? TrailError)?.code == .capabilityUnavailable)
        #expect(harness.host.requests.count == 1)
        #expect(harness.fake.calls.isEmpty)
    }

    @Test("A precheck refusal runs nothing")
    func precheckRefusal() async throws {
        let harness = Harness(host: .installed, platforms: ["iPhoneSimulator"])
        let thrown = await thrownError { try await harness.provider.installApplication(at: appURL) }
        #expect(reason(of: thrown) == PhysicalDeviceDiagnostic.simulatorBuild.rawValue)
        #expect(harness.host.requests.isEmpty)
        #expect(harness.fake.calls.isEmpty)
    }

    @Test("The artifact is remembered only when the install succeeded")
    func remembersOnSuccess() async throws {
        let failed = Harness(host: failure(stderr: "no"))
        _ = await thrownError { try await failed.provider.installApplication(at: appURL) }
        #expect(failed.book.entry(for: "com.example.app") == nil)

        let interrupted = Harness(host: .interrupted(.timedOut))
        _ = await thrownError { try await interrupted.provider.installApplication(at: appURL) }
        #expect(interrupted.book.entry(for: "com.example.app") == nil)

        let installed = Harness(host: .installed)
        _ = try await installed.provider.installApplication(at: ipaURL)
        #expect(installed.book.entry(for: "com.example.app")?.url == ipaURL)
    }

    @Test("Reset installs again through the same route")
    func resetUsesSameRoute() async throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "ExampleApp-\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }

        var script = FakeIOSDeviceServices.Script()
        script.apps = []
        let harness = Harness(host: .installed, script: script)
        _ = try await harness.provider.installApplication(at: url)
        try await harness.provider.resetApplication("com.example.app")
        #expect(harness.host.requests == [.init(url: url, udid: udid), .init(url: url, udid: udid)])
        #expect(!harness.fake.calls.contains(.install(url)))
        #expect(harness.fake.calls.contains(.uninstall(bundleIdentifier: "com.example.app")))
    }

    @Test("A timeout or a cancellation after the command started is an unknown outcome, with no second attempt",
          arguments: [IOSDeviceHostInstallInterruption.timedOut, .cancelled])
    func interruptions(kind: IOSDeviceHostInstallInterruption) async throws {
        let harness = Harness(host: .interrupted(kind))
        let thrown = await thrownError { try await harness.provider.installApplication(at: appURL) }
        let trail = try #require(thrown as? TrailError)
        #expect(trail.code == .actionOutcomeUnknown)
        #expect(!trail.retryable)
        #expect(trail.isGenerationIntact)
        #expect(harness.fake.calls.isEmpty)
        #expect(harness.host.requests.count == 1)
    }

    @Test("A cancellation before the command started stays a cancellation")
    func cancelledBeforeStart() async throws {
        let harness = Harness(host: .cancelledBeforeStart)
        let thrown = await thrownError { try await harness.provider.installApplication(at: appURL) }
        #expect(thrown is CancellationError)
        #expect(harness.fake.calls.isEmpty)
    }

    @Test("A host tool that could not run is an error of the call, with no second attempt")
    func unexpectedFailure() async throws {
        let harness = Harness(host: .unexpected)
        let thrown = await thrownError { try await harness.provider.installApplication(at: appURL) }
        #expect(thrown is TrailError)
        #expect(harness.fake.calls.isEmpty)
    }

    @Test("A lookup of the host tool that timed out fails the install: no device-services attempt, no Xcode hint")
    func lookupTimeout() async throws {
        let harness = Harness(host: .lookupTimedOut)
        let thrown = await thrownError { try await harness.provider.installApplication(at: appURL) }
        let trail = try #require(thrown as? TrailError)
        #expect(trail.code == .timeout)
        #expect(trail.retryable)
        #expect(!trail.message.contains("Xcode"))
        #expect(harness.fake.calls.isEmpty)
    }

    @Test("The device-services path says what to do when it fails: Xcode makes Trail install through CoreDevice")
    func xcodeHint() async throws {
        for failureKind in [IOSDeviceServiceFailure.unavailable("device socket io failed"), .refused("no")] {
            var script = FakeIOSDeviceServices.Script()
            script.failure = failureKind
            let harness = Harness(host: .unavailable, script: script)
            let thrown = await thrownError { try await harness.provider.installApplication(at: appURL) }
            let trail = try #require(thrown as? TrailError)
            #expect(trail.message.contains("Xcode"), "\(failureKind)")
        }
    }

    @Test("A signature diagnostic of the device-services path keeps its own message, with no Xcode hint")
    func noHintOnSignatureProblem() async throws {
        var script = FakeIOSDeviceServices.Script()
        script.failure = .refused("ApplicationVerificationFailed: 0xe8008015")
        let harness = Harness(host: .unavailable, script: script)
        let thrown = await thrownError { try await harness.provider.installApplication(at: appURL) }
        let trail = try #require(thrown as? TrailError)
        #expect(reason(of: trail) == PhysicalDeviceDiagnostic.signatureInvalidForUDID.rawValue)
        #expect(!trail.message.contains("Xcode"))
    }
}

@Suite("Reading the failure of a devicectl install")
struct IOSDeviceHostInstallFailureMapperTests {
    private func map(json: String? = nil, stderr: String = "") -> TrailError {
        IOSDeviceHostInstallFailureMapper.trailError(
            IOSDeviceHostInstallFailure(termination: "exited(1)", outputJSON: json.map { Data($0.utf8) }, standardError: stderr),
            deviceID: deviceID
        )
    }

    @Test("A signature or profile refusal in the error becomes the signature diagnostic")
    func signature() {
        let json = #"{"info":{"outcome":"failed"},"error":{"code":3002,"userInfo":{"NSLocalizedDescription":{"string":"Failed to install the app: ApplicationVerificationFailed (0xe8008015)"}}}}"#
        let error = map(json: json)
        #expect(error.code == .invalidArgument)
        #expect(reason(of: error) == PhysicalDeviceDiagnostic.signatureInvalidForUDID.rawValue)
        #expect(error.isGenerationIntact)
    }

    @Test("An expired profile is told as expired")
    func expired() {
        let json = #"{"error":{"localizedDescription":"The provisioning profile has expired."}}"#
        #expect(reason(of: map(json: json)) == PhysicalDeviceDiagnostic.profileExpired.rawValue)
    }

    @Test("A locked device asks the user to unlock it; blocked is not locked")
    func locked() {
        let error = map(json: #"{"error":{"localizedDescription":"The device is locked."}}"#)
        #expect(error.code == .deviceNotReady)
        #expect(reason(of: error) == PhysicalDeviceDiagnostic.requiresUnlock.rawValue)
        #expect(error.message.contains("unlock"))

        let blocked = map(json: #"{"error":{"localizedDescription":"Access was blocked."}}"#)
        #expect(reason(of: blocked) == IOSDeviceFailureContainment.deviceRefusedReason)
    }

    @Test("Text that only mentions locked things is not a locked device")
    func lockedNeedsTheDevice() {
        let keychain = map(json: #"{"error":{"localizedDescription":"The keychain is locked."}}"#)
        #expect(reason(of: keychain) == IOSDeviceFailureContainment.deviceRefusedReason)
    }

    @Test("A tool killed by a signal may have finished the transfer: the outcome is unknown")
    func signaled() {
        let error = IOSDeviceHostInstallFailureMapper.trailError(
            IOSDeviceHostInstallFailure(termination: "signaled(9)", outputJSON: nil, standardError: ""),
            deviceID: deviceID
        )
        #expect(error.code == .actionOutcomeUnknown)
        #expect(!error.retryable)
    }

    @Test("A device CoreDevice cannot reach is told as unreachable, and the Session goes on")
    func unavailable() {
        let error = map(json: #"{"error":{"localizedDescription":"The device is not connected."}}"#)
        #expect(reason(of: error) == PhysicalDeviceDiagnostic.deviceDisconnected.rawValue)
        #expect(error.isGenerationIntact)
    }

    @Test("An unknown failure JSON still gives the general error with the tool's message")
    func unknownShape() {
        let json = #"{"something":{"else":["entirely"]},"error":{"weird":[{"deep":"Strange failure text"}]}}"#
        let error = map(json: json, stderr: "ERROR: the install did not complete\n")
        #expect(error.code == .capabilityUnavailable)
        #expect(error.message.contains("the install did not complete"))
        #expect(reason(of: error) == IOSDeviceFailureContainment.deviceRefusedReason)
    }

    @Test("No JSON, broken JSON and no message at all still give a useful error")
    func noJSON() {
        #expect(map(stderr: "Could not do it\n").message.contains("Could not do it"))
        #expect(map(json: "not json {", stderr: "last line").message.contains("last line"))
        #expect(map().message.contains(IOSDeviceHostInstallFailureMapper.fallbackMessage))
    }

    @Test("The message for the person is bounded")
    func bounded() {
        let long = String(repeating: "x", count: 5_000)
        let error = map(json: #"{"error":{"NSLocalizedDescription":"\#(long)"}}"#)
        #expect(error.message.count < IOSDeviceHostInstallFailureMapper.messageLimit + 200)
    }
}
