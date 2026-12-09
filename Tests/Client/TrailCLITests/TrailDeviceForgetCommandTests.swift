import Foundation
import Synchronization
import Testing
import TrailClient

@testable import TrailCommandLine

@Suite("Trail CLI known devices")
struct TrailDeviceForgetCommandTests {
    private static let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "forget")

    private final class Capture: Sendable {
        private struct State: Sendable {
            var output = ""
            var forgotten: [String] = []
            var deleted: [String] = []
        }

        private let state = Mutex(State())
        let devices: [DeviceDescriptor]

        init(devices: [DeviceDescriptor] = []) { self.devices = devices }

        var output: String { state.withLock { $0.output } }
        var forgotten: [String] { state.withLock { $0.forgotten } }
        var deleted: [String] { state.withLock { $0.deleted } }

        func environment() -> TrailCommandEnvironment {
            TrailCommandEnvironment(
                variables: [:],
                daemonStatus: { .stopped },
                ensureDaemon: { throw TrailClientError(code: .internal, message: "unexpected") },
                shutdownDaemon: { nil },
                devices: {
                    DeviceList(devices: self.devices, diagnostics: [], metadata: TrailDeviceForgetCommandTests.metadata)
                },
                forgetDevice: { deviceID in
                    self.state.withLock { $0.forgotten.append(deviceID) }
                    return DeviceForgetReceipt(deviceID: deviceID, metadata: TrailDeviceForgetCommandTests.metadata)
                },
                deleteDevice: { deviceID in
                    self.state.withLock { $0.deleted.append(deviceID) }
                    return DeviceDeleteReceipt(deviceID: deviceID, metadata: TrailDeviceForgetCommandTests.metadata)
                },
                sessions: { SessionList(sessions: [], metadata: TrailDeviceForgetCommandTests.metadata) },
                probeSession: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
                openSessionHold: { _ in throw TrailClientError(code: .internal, message: "unexpected") },
                waitForInterrupt: {},
                writeStandardOutput: { text in self.state.withLock { $0.output += text } },
                writeStandardError: { _ in }
            )
        }
    }

    private static func physical(
        presence: DevicePresence,
        lastSeenMilliseconds: Int64? = nil
    ) -> DeviceDescriptor {
        let connected = presence == .connected
        return DeviceDescriptor(
            deviceID: "ios-device:0001",
            reference: "ios-1",
            platform: .ios,
            environment: .physical,
            name: "Test iPhone",
            runtime: "iOS 27",
            observedState: connected ? .started : .unavailable,
            bootIdentity: nil,
            sessionReadiness: .notProbed,
            diagnostic: nil,
            physicalConnection: connected
                ? PhysicalDeviceConnection(transports: [.usb], activeTransport: .usb, hardwareModel: "iPhone")
                : nil,
            observedMonotonicNanoseconds: 1,
            presence: presence,
            isKnown: true,
            lastSeenMilliseconds: lastSeenMilliseconds,
            lastTransport: .usb,
            displayState: connected ? .connected : .disconnected
        )
    }

    @Test("devices forget asks the daemon to forget the device and says so")
    func forgetSucceeds() async throws {
        let capture = Capture()
        try await TrailCommand.execute(
            arguments: ["devices", "forget", "ios-1", "--confirm"],
            environment: capture.environment()
        )
        #expect(capture.forgotten == ["ios-1"])
        #expect(capture.output == "Forgot ios-1. If Trail was using it, `trail devices release ios-1` stops that first.\n")
    }

    @Test("devices forget without --confirm runs nothing and says how to go ahead")
    func forgetNeedsConfirm() async throws {
        let capture = Capture()
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["devices", "forget", "ios-1"],
                environment: capture.environment()
            )
        }
        #expect(capture.forgotten.isEmpty)
    }

    @Test("devices forget --json is the devices.forget envelope")
    func forgetJSON() async throws {
        let capture = Capture()
        try await TrailCommand.execute(
            arguments: ["devices", "forget", "ios-1", "--confirm", "--json"],
            environment: capture.environment()
        )
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(capture.output.utf8)) as? [String: Any]
        )
        #expect(object["command"] as? String == "devices.forget")
        #expect(object["status"] as? String == "success")
    }

    @Test("devices delete asks the daemon to delete the device and says so")
    func deleteSucceeds() async throws {
        let capture = Capture()
        try await TrailCommand.execute(
            arguments: ["devices", "delete", "sim-1", "--confirm"],
            environment: capture.environment()
        )
        #expect(capture.deleted == ["sim-1"])
        #expect(capture.output == "Deleted sim-1.\n")
    }

    @Test("devices delete without --confirm runs nothing")
    func deleteNeedsConfirm() async throws {
        let capture = Capture()
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["devices", "delete", "sim-1"],
                environment: capture.environment()
            )
        }
        #expect(capture.deleted.isEmpty)
    }

    @Test("devices delete --json is the devices.delete envelope")
    func deleteJSON() async throws {
        let capture = Capture()
        try await TrailCommand.execute(
            arguments: ["devices", "delete", "sim-1", "--confirm", "--json"],
            environment: capture.environment()
        )
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(capture.output.utf8)) as? [String: Any]
        )
        #expect(object["command"] as? String == "devices.delete")
        #expect(object["status"] as? String == "success")
    }

    @Test("a disconnected device lists as unavailable, with no transport")
    func listDisconnected() async throws {
        let milliseconds: Int64 = 1_700_000_000_000
        let capture = Capture(devices: [Self.physical(presence: .disconnected, lastSeenMilliseconds: milliseconds)])
        try await TrailCommand.execute(arguments: ["devices", "list"], environment: capture.environment())
        let line = capture.output.split(separator: "\n").first.map(String.init) ?? ""
        // The brief list: a disconnected device is `unavailable` and has no transport.
        #expect(line == "ios-1\tunavailable\tios/physical\tfree\tTest iPhone", "\(line)")
        #expect(!line.contains("(usb)"))
    }

    @Test("a connected device lists as on, with its transport")
    func listConnected() async throws {
        let capture = Capture(devices: [Self.physical(presence: .connected)])
        try await TrailCommand.execute(arguments: ["devices", "list"], environment: capture.environment())
        #expect(capture.output == "ios-1\ton\tios/physical(usb)\tfree\tTest iPhone\n")
    }
}
