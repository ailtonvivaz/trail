import Foundation
import Testing

@testable import TrailAndroidEmulatorControl

private let discoverySample = """
emulator.build=16740729
avd.id=Trail_Tools_API_36
port.serial=5554
avd.dir=/Users/dev/.android/avd/Trail_Tools_API_36.avd
cmdline="/Users/dev/Library/Android/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless" "-avd" "Trail_Tools_API_36" "-camera-back" "virtualscene" "-no-window" "-gpu" "host" "-grpc" "8600" "-grpc-use-token"
grpc.token=REDACTED
grpc.port=8600
"""

private let jwtSample = """
emulator.build=16740729
avd.id=Studio_AVD
port.serial=5556
avd.dir=/Users/dev/.android/avd/Studio_AVD.avd
cmdline="/sdk/emulator/emulator" "-avd" "Studio_AVD" "-camera-back" "webcam0"
grpc.port=8554
"""

@Suite("Android Emulator control endpoint discovery")
struct AndroidEmulatorControlEndpointTests {
    @Test("Parses a Trail-booted Emulator's discovery file")
    func parsesTrailBoot() throws {
        let endpoint = try #require(
            AndroidEmulatorControlEndpointLocator.parse(discoveryFile: discoverySample, fileName: "pid_12345.ini"))

        #expect(endpoint.processID == 12345)
        #expect(endpoint.avdName == "Trail_Tools_API_36")
        #expect(endpoint.port == 8600)
        #expect(endpoint.token == "REDACTED")
        #expect(endpoint.avdDirectory?.path == "/Users/dev/.android/avd/Trail_Tools_API_36.avd")
        #expect(endpoint.cameraBack == "virtualscene")
        #expect(endpoint.arguments.first?.hasSuffix("qemu-system-aarch64-headless") == true)
        #expect(endpoint.arguments.contains("-grpc-use-token"))
        #expect(endpoint.arguments.count == 11)
    }

    @Test("A JWT Emulator has no token and keeps its own camera-back")
    func parsesWithoutToken() throws {
        let endpoint = try #require(
            AndroidEmulatorControlEndpointLocator.parse(discoveryFile: jwtSample, fileName: "pid_7.ini"))

        #expect(endpoint.token == nil)
        #expect(endpoint.port == 8554)
        #expect(endpoint.cameraBack == "webcam0")
    }

    @Test("An empty token reads as no token")
    func emptyTokenIsNil() throws {
        let text = discoverySample.replacingOccurrences(of: "grpc.token=REDACTED", with: "grpc.token=")
        let endpoint = try #require(
            AndroidEmulatorControlEndpointLocator.parse(discoveryFile: text, fileName: "pid_1.ini"))

        #expect(endpoint.token == nil)
    }

    @Test(
        "Files without a pid name, AVD or port do not parse",
        arguments: [
            ("pid_abc.ini", discoverySample),
            ("pid_1.ini", discoverySample.replacingOccurrences(of: "avd.id=Trail_Tools_API_36\n", with: "")),
            ("pid_1.ini", discoverySample.replacingOccurrences(of: "grpc.port=8600", with: "")),
            ("pid_1.ini", discoverySample.replacingOccurrences(of: "grpc.port=8600", with: "grpc.port=0")),
        ])
    func rejectsIncomplete(fileName: String, text: String) {
        #expect(AndroidEmulatorControlEndpointLocator.parse(discoveryFile: text, fileName: fileName) == nil)
    }

    @Test("Reads the console port ADB names the Emulator by")
    func parsesConsolePort() throws {
        let endpoint = try #require(
            AndroidEmulatorControlEndpointLocator.parse(discoveryFile: discoverySample, fileName: "pid_1.ini"))

        #expect(endpoint.consolePort == 5554)
        #expect(AndroidEmulatorControlEndpointLocator.consolePort(serial: "emulator-5560") == 5560)
        #expect(AndroidEmulatorControlEndpointLocator.consolePort(serial: "R5CT1234") == nil)
        #expect(AndroidEmulatorControlEndpointLocator.consolePort(serial: "emulator-") == nil)
    }

    @Test("endpoint(serial:) matches the live Emulator by its console port")
    func findsEndpointBySerial() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-control-serial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try discoverySample.write(
            to: directory.appendingPathComponent("pid_10.ini"), atomically: true, encoding: .utf8)
        try discoverySample
            .replacingOccurrences(of: "port.serial=5554", with: "port.serial=5560")
            .replacingOccurrences(of: "grpc.port=8600", with: "grpc.port=8660")
            .write(to: directory.appendingPathComponent("pid_20.ini"), atomically: true, encoding: .utf8)

        let endpoint = AndroidEmulatorControlEndpointLocator.endpoint(
            serial: "emulator-5560", in: directory, isAlive: { _ in true })

        #expect(endpoint?.processID == 20)
        #expect(endpoint?.port == 8660)
        #expect(
            AndroidEmulatorControlEndpointLocator.endpoint(
                serial: "emulator-5562", in: directory, isAlive: { _ in true }) == nil)
        #expect(
            AndroidEmulatorControlEndpointLocator.endpoint(
                serial: "emulator-5560", in: directory, isAlive: { _ in false }) == nil)
    }

    @Test("cmdline tokenizing honors quotes and spaces inside them")
    func tokenizes() {
        #expect(
            AndroidEmulatorControlEndpointLocator.tokenize("\"/a b/emu\" \"-avd\" \"X\" -plain \"\"")
                == ["/a b/emu", "-avd", "X", "-plain", ""])
        #expect(AndroidEmulatorControlEndpointLocator.tokenize("").isEmpty)
    }

    @Test("cameraBack is nil without the flag or a value")
    func cameraBackAbsent() {
        let none = AndroidEmulatorControlEndpoint(
            processID: 1, avdName: "A", port: 1, token: nil, avdDirectory: nil, arguments: ["-avd", "A"])
        let dangling = AndroidEmulatorControlEndpoint(
            processID: 1, avdName: "A", port: 1, token: nil, avdDirectory: nil, arguments: ["-camera-back"])

        #expect(none.cameraBack == nil)
        #expect(dangling.cameraBack == nil)
    }

    @Test("endpoint() skips dead pids and picks the newest live file of the AVD")
    func skipsDeadProcesses() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-control-endpoint-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func write(_ name: String, port: Int, avd: String = "Trail_Tools_API_36", age: TimeInterval) throws {
            let text = discoverySample
                .replacingOccurrences(of: "grpc.port=8600", with: "grpc.port=\(port)")
                .replacingOccurrences(of: "avd.id=Trail_Tools_API_36", with: "avd.id=\(avd)")
            let url = directory.appendingPathComponent(name)
            try text.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
        }
        try write("pid_100.ini", port: 8601, age: 10)  // oldest live
        try write("pid_200.ini", port: 8602, age: 5)  // newest live
        try write("pid_300.ini", port: 8603, age: 1)  // newest but dead
        try write("pid_400.ini", port: 8604, avd: "Other", age: 0)
        try "junk".write(to: directory.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

        let live: Set<Int32> = [100, 200, 400]
        let endpoint = AndroidEmulatorControlEndpointLocator.endpoint(
            avdName: "Trail_Tools_API_36", in: directory, isAlive: { live.contains($0) })

        #expect(endpoint?.processID == 200)
        #expect(endpoint?.port == 8602)
        #expect(
            AndroidEmulatorControlEndpointLocator.endpoint(
                avdName: "Trail_Tools_API_36", in: directory, isAlive: { _ in false }) == nil)
        #expect(
            AndroidEmulatorControlEndpointLocator.endpoint(
                avdName: "Missing", in: directory, isAlive: { _ in true }) == nil)
        #expect(
            AndroidEmulatorControlEndpointLocator.endpoint(
                avdName: "X", in: directory.appendingPathComponent("nope"), isAlive: { _ in true }) == nil)
    }
}
