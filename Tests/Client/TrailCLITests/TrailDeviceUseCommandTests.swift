import Foundation
import Synchronization
import Testing
import TrailClient

@testable import TrailCommandLine

@Suite("Trail CLI device use")
struct TrailDeviceUseCommandTests {
    private static let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "use")

    private final class Capture: Sendable {
        private struct State: Sendable {
            var output = ""
            var errorOutput = ""
            var used: [String] = []
            var released: [String] = []
            var tookOver: [String] = []
            var preferences = PhysicalDevicePreferences(turnOnWirelessWhenPlugged: false)
        }

        private let state = Mutex(State())
        let devices: [DeviceDescriptor]

        init(devices: [DeviceDescriptor] = []) { self.devices = devices }

        var output: String { state.withLock { $0.output } }
        var errorOutput: String { state.withLock { $0.errorOutput } }
        var used: [String] { state.withLock { $0.used } }
        var released: [String] { state.withLock { $0.released } }
        var tookOver: [String] { state.withLock { $0.tookOver } }
        var preferences: PhysicalDevicePreferences { state.withLock { $0.preferences } }

        func environment() -> TrailCommandEnvironment {
            TrailCommandEnvironment(
                variables: [:],
                daemonStatus: { .stopped },
                ensureDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
                shutdownDaemon: { nil },
                devices: {
                    DeviceList(devices: self.devices, diagnostics: [], metadata: TrailDeviceUseCommandTests.metadata)
                },
                takeOverDevice: { deviceID in
                    self.state.withLock { $0.tookOver.append(deviceID) }
                    return DeviceTakeOverReceipt(
                        deviceID: deviceID,
                        previousHolder: nil,
                        metadata: TrailDeviceUseCommandTests.metadata
                    )
                },
                useDevice: { deviceID in
                    self.state.withLock { $0.used.append(deviceID) }
                    return DeviceUseReceipt(
                        deviceID: deviceID,
                        usage: DeviceUsage(state: .inUse, requested: true),
                        metadata: TrailDeviceUseCommandTests.metadata
                    )
                },
                releaseDevice: { deviceID in
                    self.state.withLock { $0.released.append(deviceID) }
                    return DeviceUseReleaseReceipt(
                        deviceID: deviceID,
                        released: true,
                        metadata: TrailDeviceUseCommandTests.metadata
                    )
                },
                physicalDevicePreferences: { self.state.withLock { $0.preferences } },
                setPhysicalDevicePreferences: { preferences in
                    self.state.withLock { $0.preferences = preferences }
                    return preferences
                },
                sessions: { SessionList(sessions: [], metadata: TrailDeviceUseCommandTests.metadata) },
                probeSession: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
                openSessionHold: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
                waitForInterrupt: {},
                writeStandardOutput: { text in self.state.withLock { $0.output += text } },
                writeStandardError: { text in self.state.withLock { $0.errorOutput += text } }
            )
        }
    }

    private static func phone(
        reference: String,
        usage: DeviceUsage?,
        displayState: DeviceDisplayState = .connected
    ) -> DeviceDescriptor {
        DeviceDescriptor(
            deviceID: "ios-device:\(reference)",
            reference: reference,
            platform: .ios,
            environment: .physical,
            name: "Phone \(reference)",
            runtime: "iOS 27",
            observedState: .started,
            bootIdentity: nil,
            sessionReadiness: .notProbed,
            diagnostic: nil,
            physicalConnection: PhysicalDeviceConnection(transports: [.usb], activeTransport: .usb, hardwareModel: "iPhone"),
            observedMonotonicNanoseconds: 1,
            presence: .connected,
            isKnown: true,
            lastTransport: .usb,
            displayState: displayState,
            usage: usage
        )
    }

    @Test("devices use asks the daemon to use the device and says it is in use")
    func use() async throws {
        let capture = Capture()
        try await TrailCommand.execute(arguments: ["devices", "use", "ios-1"], environment: capture.environment())
        #expect(capture.used == ["ios-1"])
        #expect(capture.output.hasPrefix("ios-1 is in use."), "\(capture.output)")
    }

    @Test("devices use --json is the devices.use envelope")
    func useJSON() async throws {
        let capture = Capture()
        try await TrailCommand.execute(arguments: ["devices", "use", "ios-1", "--json"], environment: capture.environment())
        let object = try #require(JSONSerialization.jsonObject(with: Data(capture.output.utf8)) as? [String: Any])
        #expect(object["command"] as? String == "devices.use")
        #expect(object["status"] as? String == "success")
    }

    @Test("devices release stops a device nobody else uses without --confirm")
    func release() async throws {
        let capture = Capture(devices: [
            Self.phone(reference: "ios-1", usage: DeviceUsage(state: .inUse, requested: true)),
        ])
        try await TrailCommand.execute(arguments: ["devices", "release", "ios-1"], environment: capture.environment())
        #expect(capture.released == ["ios-1"])
        #expect(capture.output == "Stopped using ios-1.\n")
    }

    @Test("devices release asks for --confirm while an agent or a CLI uses the device")
    func releaseNeedsConfirmationWhenShared() async throws {
        for kind in ["mcp", "cli"] {
            let shared = DeviceUsage(
                state: .inUse,
                requested: true,
                clients: [DeviceUsageClient(kind: kind, instanceID: "other-1")]
            )
            let capture = Capture(devices: [Self.phone(reference: "ios-1", usage: shared)])
            await #expect(throws: (any Error).self) {
                try await TrailCommand.execute(
                    arguments: ["devices", "release", "ios-1"],
                    environment: capture.environment()
                )
            }
            #expect(capture.released.isEmpty)

            try await TrailCommand.execute(
                arguments: ["devices", "release", "ios-1", "--confirm"],
                environment: capture.environment()
            )
            #expect(capture.released == ["ios-1"])
        }
    }

    @Test("devices release does not ask for a CLI whose command ended (present only during the grace)")
    func releaseIgnoresFinishedCLICommands() async throws {
        let usage = DeviceUsage(
            state: .inUse,
            requested: true,
            clients: [DeviceUsageClient(kind: "cli", instanceID: "me", active: false)]
        )
        let capture = Capture(devices: [Self.phone(reference: "ios-1", usage: usage)])
        try await TrailCommand.execute(arguments: ["devices", "release", "ios-1"], environment: capture.environment())
        #expect(capture.released == ["ios-1"])
    }

    @Test("devices release still asks for an agent that is only in its grace")
    func releaseAsksForAgentInGrace() async throws {
        let usage = DeviceUsage(
            state: .inUse,
            requested: true,
            clients: [DeviceUsageClient(kind: "mcp", instanceID: "agent", active: false)]
        )
        let capture = Capture(devices: [Self.phone(reference: "ios-1", usage: usage)])
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(arguments: ["devices", "release", "ios-1"], environment: capture.environment())
        }
        #expect(capture.released.isEmpty)
    }

    @Test("devices take-over needs --confirm and says what it ends")
    func takeOverNeedsConfirmation() async throws {
        let capture = Capture()
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(arguments: ["devices", "take-over", "ios-1"], environment: capture.environment())
        }
        #expect(capture.tookOver.isEmpty)

        try await TrailCommand.execute(
            arguments: ["devices", "take-over", "ios-1", "--confirm"],
            environment: capture.environment()
        )
        #expect(capture.tookOver == ["ios-1"])
    }

    @Test("devices take-over without --confirm fails with confirmation_required, effect and summary")
    func takeOverRefusalShape() async throws {
        let capture = Capture()
        do {
            try await TrailCommand.execute(
                arguments: ["devices", "take-over", "ios-1"],
                environment: capture.environment()
            )
            Issue.record("take-over without --confirm must be refused")
        } catch {
            // The refusal is printed as the stable envelope before the error leaves.
        }
        #expect(capture.errorOutput.contains("confirmation_required"), "\(capture.errorOutput)")
        #expect(capture.errorOutput.contains("device_take_over"), "\(capture.errorOutput)")
        #expect(capture.tookOver.isEmpty)
    }

    @Test("devices release does not ask when only a Desktop window uses the device")
    func releaseIgnoresDesktopClients() async throws {
        let usage = DeviceUsage(
            state: .inUse,
            requested: true,
            clients: [DeviceUsageClient(kind: "desktop", instanceID: "desk-1")]
        )
        let capture = Capture(devices: [Self.phone(reference: "ios-1", usage: usage)])
        try await TrailCommand.execute(arguments: ["devices", "release", "ios-1"], environment: capture.environment())
        #expect(capture.released == ["ios-1"])
    }

    @Test("devices release of a device the list does not show needs --confirm: it cannot be checked")
    func releaseUnknownDeviceNeedsConfirmation() async throws {
        let capture = Capture()
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(arguments: ["devices", "release", "ios-1"], environment: capture.environment())
        }
        #expect(capture.released.isEmpty)
        try await TrailCommand.execute(
            arguments: ["devices", "release", "ios-1", "--confirm"],
            environment: capture.environment()
        )
        #expect(capture.released == ["ios-1"])
    }

    @Test("wifi-on-plug prints the value, sets it, and prints it again")
    func wifiOnPlug() async throws {
        let capture = Capture()
        try await TrailCommand.execute(arguments: ["devices", "wifi-on-plug"], environment: capture.environment())
        #expect(capture.output == "wifi-on-plug: off\n")
        try await TrailCommand.execute(arguments: ["devices", "wifi-on-plug", "on"], environment: capture.environment())
        #expect(capture.preferences.turnOnWirelessWhenPlugged)
        #expect(capture.output.hasSuffix("wifi-on-plug: on\n"))
        try await TrailCommand.execute(arguments: ["devices", "wifi-on-plug", "off"], environment: capture.environment())
        #expect(!capture.preferences.turnOnWirelessWhenPlugged)
    }

    @Test("wifi-on-plug rejects a value that is not on or off")
    func wifiOnPlugInvalid() async throws {
        let capture = Capture()
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(arguments: ["devices", "wifi-on-plug", "maybe"], environment: capture.environment())
        }
    }

    @Test("the list has a USE column: free, thisTrail, otherTrail")
    func listUseColumn() async throws {
        let capture = Capture(devices: [
            Self.phone(reference: "a", usage: .free),
            Self.phone(reference: "b", usage: DeviceUsage(state: .opening, requested: true), displayState: .opening),
            Self.phone(reference: "c", usage: DeviceUsage(state: .inUse, requested: true), displayState: .inUse),
            Self.phone(reference: "d", usage: DeviceUsage(state: .reconnecting, requested: true), displayState: .reconnecting),
            Self.phone(reference: "e", usage: DeviceUsage(state: .failed, requested: true), displayState: .failed),
            Self.phone(reference: "f", usage: .free, displayState: .inUseByOtherTrail),
        ])
        try await TrailCommand.execute(arguments: ["devices", "list"], environment: capture.environment())
        let columns = capture.output.split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
        #expect(
            columns.map { $0[3] } == ["free", "thisTrail", "thisTrail", "thisTrail", "thisTrail", "otherTrail"],
            "\(capture.output)")
        #expect(columns.map { $0[1] } == Array(repeating: "on", count: 6))
    }
}
