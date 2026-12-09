import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

struct TrailDeviceLifecycleCommandTests {
    @Test("devices start forwards the selector and emits the receipt")
    func startForwardsSelector() async throws {
        let output = LifecycleOutput()
        let requested = LifecycleOutput()
        let environment = makeEnvironment(
            output: output,
            startDevice: { selector, coldBoot in
                requested.text.withLock { $0 += selector + (coldBoot ? " cold" : "") }
                return DeviceStartReceipt(
                    device: lifecycleDevice(state: .started),
                    alreadyStarted: false,
                    metadata: lifecycleMetadata
                )
            }
        )

        try await TrailCommand.execute(
            arguments: ["devices", "start", "7639d677", "--json"],
            environment: environment
        )

        #expect(requested.text.withLock { $0 } == "7639d677")
        let envelope = try lifecycleEnvelope(output.text.withLock { $0 })
        #expect(envelope["command"] as? String == "devices.start")
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["alreadyStarted"] as? Bool == false)
    }

    @Test("devices start --cold-boot asks for a boot without the saved snapshot")
    func startColdBoot() async throws {
        let output = LifecycleOutput()
        let requested = LifecycleOutput()
        let environment = makeEnvironment(
            output: output,
            startDevice: { selector, coldBoot in
                requested.text.withLock { $0 += selector + (coldBoot ? " cold" : "") }
                return DeviceStartReceipt(
                    device: lifecycleDevice(state: .started),
                    alreadyStarted: false,
                    metadata: lifecycleMetadata
                )
            }
        )

        try await TrailCommand.execute(
            arguments: ["devices", "start", "Pixel", "--cold-boot", "--json"],
            environment: environment
        )

        #expect(requested.text.withLock { $0 } == "Pixel cold")
    }

    @Test("devices stop reports an already stopped device in text")
    func stopReportsAlreadyStopped() async throws {
        let output = LifecycleOutput()
        let environment = makeEnvironment(
            output: output,
            stopDevice: { _ in
                DeviceStopReceipt(
                    device: lifecycleDevice(state: .stopped),
                    alreadyStopped: true,
                    metadata: lifecycleMetadata
                )
            }
        )

        try await TrailCommand.execute(
            arguments: ["devices", "stop", "iPhone 17 Pro"],
            environment: environment
        )

        #expect(output.text.withLock { $0 }.contains("iPhone 17 Pro (7639d677) was already stopped."))
    }

    @Test("devices restart forwards the selector and emits the receipt")
    func restartForwardsSelector() async throws {
        let output = LifecycleOutput()
        let requested = LifecycleOutput()
        let environment = makeEnvironment(
            output: output,
            restartDevice: { selector in
                requested.text.withLock { $0 += selector }
                return DeviceRestartReceipt(
                    device: lifecycleDevice(state: .started),
                    wasStopped: false,
                    metadata: lifecycleMetadata
                )
            }
        )

        try await TrailCommand.execute(
            arguments: ["devices", "restart", "7639d677", "--json"],
            environment: environment
        )

        #expect(requested.text.withLock { $0 } == "7639d677")
        let envelope = try lifecycleEnvelope(output.text.withLock { $0 })
        #expect(envelope["command"] as? String == "devices.restart")
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["wasStopped"] as? Bool == false)
    }

    @Test("devices restart reports a device restarted in text")
    func restartReportsInText() async throws {
        let output = LifecycleOutput()
        let environment = makeEnvironment(
            output: output,
            restartDevice: { _ in
                DeviceRestartReceipt(
                    device: lifecycleDevice(state: .started),
                    wasStopped: false,
                    metadata: lifecycleMetadata
                )
            }
        )

        try await TrailCommand.execute(
            arguments: ["devices", "restart", "iPhone 17 Pro"],
            environment: environment
        )

        #expect(output.text.withLock { $0 }.contains("iPhone 17 Pro (7639d677) restarted."))
    }
}

private final class LifecycleOutput: Sendable {
    let text = Mutex("")
}

private func makeEnvironment(
    output: LifecycleOutput,
    startDevice: @escaping @Sendable (String, Bool) async throws -> DeviceStartReceipt = { _, _ in
        throw unexpected()
    },
    stopDevice: @escaping @Sendable (String) async throws -> DeviceStopReceipt = { _ in
        throw unexpected()
    },
    restartDevice: @escaping @Sendable (String) async throws -> DeviceRestartReceipt = { _ in
        throw unexpected()
    }
) -> TrailCommandEnvironment {
    TrailCommandEnvironment(
        daemonStatus: { .stopped },
        ensureDaemon: { throw unexpected() },
        shutdownDaemon: { throw unexpected() },
        devices: { throw unexpected() },
        startDevice: startDevice,
        stopDevice: stopDevice,
        restartDevice: restartDevice,
        sessions: { throw unexpected() },
        probeSession: { _ in throw unexpected() },
        openSessionHold: { _ in throw unexpected() },
        waitForInterrupt: {},
        writeStandardOutput: { value in output.text.withLock { $0 += value } },
        writeStandardError: { _ in }
    )
}

private func lifecycleDevice(state: DeviceObservedState) -> DeviceDescriptor {
    DeviceDescriptor(
        deviceID: "ios-simulator:7639d677-0000-4000-8000-000000000001",
        reference: "7639d677",
        platform: .ios,
        environment: .simulator,
        name: "iPhone 17 Pro",
        runtime: "iOS 27.2",
        observedState: state,
        bootIdentity: state == .started ? "boot" : nil,
        sessionReadiness: .notProbed,
        diagnostic: nil,
        observedMonotonicNanoseconds: 1
    )
}

private let lifecycleMetadata = ResponseMetadata(protocolVersion: .current, correlationID: "lifecycle")

private func lifecycleEnvelope(_ text: String) throws -> [String: Any] {
    let line = try #require(text.split(separator: "\n").last)
    return try #require(
        try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
    )
}

private func unexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected device lifecycle CLI test operation.")
}

struct TrailScreenshotVisionOptionTests {
    @Test("--vision and --level parse into one simulation; a lone --level is refused")
    func parsesVision() throws {
        #expect(try visionSimulation(nil, level: nil) == nil)
        #expect(
            try visionSimulation("blurred", level: 2)
                == VisualAccessibilitySimulation(mode: .blurred, level: VisualAccessibilityLevel(rawValue: 2))
        )
        #expect(throws: (any Error).self) { try visionSimulation(nil, level: 3) }
        #expect(throws: (any Error).self) { try visionSimulation("sepia", level: nil) }
        #expect(throws: (any Error).self) { try visionSimulation("protan", level: 11) }
    }
}

struct TrailDeviceModelCommandTests {
    @Test("devices model describes the model without downloading it")
    func describes() async throws {
        let output = LifecycleOutput()
        let downloads = Mutex(0)
        let environment = TrailCommandEnvironment(
            daemonStatus: { .stopped },
            ensureDaemon: { throw unexpected() },
            shutdownDaemon: { throw unexpected() },
            devices: { throw unexpected() },
            resolveDeviceModel: { selector in
                #expect(selector == "Duo")
                return modelDescriptor
            },
            downloadDeviceModel: { _ in
                downloads.withLock { $0 += 1 }
                throw unexpected()
            },
            sessions: { throw unexpected() },
            probeSession: { _ in throw unexpected() },
            openSessionHold: { _ in throw unexpected() },
            waitForInterrupt: {},
            writeStandardOutput: { value in output.text.withLock { $0 += value } },
            writeStandardError: { _ in }
        )

        try await TrailCommand.execute(arguments: ["devices", "model", "Duo", "--json"], environment: environment)

        #expect(downloads.withLock { $0 } == 0)
        let envelope = try lifecycleEnvelope(output.text.withLock { $0 })
        #expect(envelope["command"] as? String == "devices.model")
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["deviceId"] as? String == modelDescriptor.deviceID)
        #expect(data["sha256"] as? String == modelDescriptor.sha256)
        #expect(data["byteCount"] as? Int == 5)
        #expect(data["kind"] as? String == "foldable3d")
        #expect(data["variants"] as? [String] == ["Dark", "Light"])
        #expect(data["outputPath"] == nil)
    }

    @Test("devices model --out writes the downloaded model and removes the staging file")
    func downloads() async throws {
        let output = LifecycleOutput()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-cli-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                Issue.record("Could not remove the test directory: \(error)")
            }
        }
        let staging = directory.appendingPathComponent("staging.usdz")
        let written = Mutex<[URL: Data]>([:])
        let environment = TrailCommandEnvironment(
            daemonStatus: { .stopped },
            ensureDaemon: { throw unexpected() },
            shutdownDaemon: { throw unexpected() },
            devices: { throw unexpected() },
            resolveDeviceModel: { _ in modelDescriptor },
            downloadDeviceModel: { descriptor in
                #expect(descriptor == modelDescriptor)
                try Data([1, 2, 3, 4, 5]).write(to: staging)
                return staging
            },
            sessions: { throw unexpected() },
            probeSession: { _ in throw unexpected() },
            openSessionHold: { _ in throw unexpected() },
            currentDirectory: directory,
            writeFile: { data, destination, _ in written.withLock { $0[destination] = data } },
            waitForInterrupt: {},
            writeStandardOutput: { value in output.text.withLock { $0 += value } },
            writeStandardError: { _ in }
        )

        try await TrailCommand.execute(
            arguments: ["devices", "model", "Duo", "--out", "duo.usdz"],
            environment: environment
        )

        let destination = directory.appendingPathComponent("duo.usdz").standardizedFileURL
        #expect(written.withLock { $0[destination] } == Data([1, 2, 3, 4, 5]))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(output.text.withLock { $0 }.contains("Written to \(destination.path)"))
    }
}

private let modelDescriptor = DeviceModelDescriptor(
    deviceID: "ios-simulator:duo",
    kind: .foldable3d,
    format: .usdz,
    sha256: String(repeating: "ab", count: 32),
    byteCount: 5,
    sourceRevision: "xcode-17A1:SharedFrameworks/V68.usdz@1700000000",
    variants: ["Dark", "Light"],
    metadata: lifecycleMetadata
)
