import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulatorControl

@Suite("Android Emulator connection mapping")
struct AndroidEmulatorFoldControlTests {
    @Test("Every posture survives the round trip through the Emulator's enum")
    func postureRoundTrip() {
        for posture in AndroidEmulatorPosture.allCases {
            let number = AndroidEmulatorConnection.postureValue(posture).rawValue
            #expect(AndroidEmulatorConnection.posture(number: number) == posture)
        }
    }

    @Test("Unknown, max and out-of-range posture numbers read as no posture")
    func unknownPosture() {
        #expect(AndroidEmulatorConnection.posture(number: 0) == nil)
        #expect(AndroidEmulatorConnection.posture(number: 6) == nil)
        #expect(AndroidEmulatorConnection.posture(number: 42) == nil)
        #expect(AndroidEmulatorConnection.posture(number: 1) == .closed)
        #expect(AndroidEmulatorConnection.posture(number: 2) == .halfOpened)
        #expect(AndroidEmulatorConnection.posture(number: 3) == .opened)
    }

    @Test("Rotation needs three components and keeps them as read")
    func rotationDecoding() throws {
        let rotation = try AndroidEmulatorConnection.rotation(from: [-0.0, 0, -90], avd: "A")
        #expect(rotation == AndroidEmulatorRotation(x: 0, y: 0, z: -90))
        #expect(throws: TrailError.self) {
            try AndroidEmulatorConnection.rotation(from: [0, 0], avd: "A")
        }
    }

    @Test("An Emulator Trail did not start has no token and no fold control")
    func requiresToken() {
        let endpoint = AndroidEmulatorControlEndpoint(
            processID: 1, avdName: "Studio", port: 8554, token: nil, avdDirectory: nil, arguments: [])
        #expect(throws: TrailError.self) {
            _ = try AndroidEmulatorConnection(endpoint: endpoint)
        }
    }
}

/// Drives a running Trail-started Pixel Fold Emulator over one persistent connection. Opt-in and
/// WRITING (posture, hinge, rotation):
/// `TRAIL_LIVE_ANDROID_FOLD_SERIAL=emulator-5560 swift test --filter AndroidEmulatorFoldLive`.
/// Run it only on an Emulator no daemon is driving.
private let liveFoldSerial = ProcessInfo.processInfo.environment["TRAIL_LIVE_ANDROID_FOLD_SERIAL"]

@Suite("Android Emulator fold live (writes posture, hinge, rotation)", .enabled(if: liveFoldSerial != nil), .serialized)
struct AndroidEmulatorFoldLiveTests {
    @Test("Postures and angles read back exactly over one connection; per-call cost measured")
    func foldOverOneConnection() async throws {
        let serial = try #require(liveFoldSerial)
        let endpoint = try #require(AndroidEmulatorControlEndpointLocator.endpoint(serial: serial))
        let fold = try AndroidEmulatorConnection(endpoint: endpoint)
        let clock = ContinuousClock()

        let watcher = Task {
            var seen: [AndroidEmulatorPosture?] = []
            for try await posture in fold.postureChanges() { seen.append(posture) }
            return seen
        }

        for posture in [AndroidEmulatorPosture.closed, .halfOpened, .opened] {
            try await fold.setPosture(posture)
            try await Task.sleep(for: .milliseconds(300))
            #expect(try await fold.posture() == posture)
        }
        for (angle, posture) in [(10.0, AndroidEmulatorPosture.closed), (90, .halfOpened), (170, .opened)] {
            try await fold.setHingeAngle(angle)
            try await Task.sleep(for: .milliseconds(300))
            #expect(try await fold.hingeAngle() == angle)
            #expect(try await fold.posture() == posture)
        }

        // Per-call cost on a warm connection: 60 reads and 60 writes (a 1 s sweep at 60 Hz).
        let reads = try await clock.measure {
            for _ in 0 ..< 60 { _ = try await fold.hingeAngle() }
        }
        let sweep = try await clock.measure {
            for step in 0 ..< 60 { try await fold.setHingeAngle(180 - Double(step) * 3) }
        }
        try await fold.setPosture(.opened)
        let rotation = AndroidEmulatorRotation(x: 0, y: 0, z: 90)
        try await fold.setRotation(rotation)
        try await Task.sleep(for: .milliseconds(300))
        let readRotation = try await fold.rotation()
        try await fold.setRotation(AndroidEmulatorRotation(x: 0, y: 0, z: 0))
        print("fold live: 60 reads=\(reads) 60-step sweep=\(sweep) rotation=\(readRotation)")
        #expect(readRotation.z == 90)

        try await Task.sleep(for: .milliseconds(500))
        await fold.close()
        let notified = try await watcher.value
        print("fold live: notified postures=\(notified)")
        #expect(notified.contains(.closed))
        #expect(notified.contains(.halfOpened))
    }
}

/// The connection's lifetime without an Emulator: nothing listens on the port, so every call
/// fails, and what matters is that `close()` ends streams and returns instead of hanging.
@Suite("Android Emulator connection lifecycle")
struct AndroidEmulatorConnectionLifecycleTests {
    private static func unreachable() -> AndroidEmulatorControlEndpoint {
        // Port 1 on loopback refuses at once.
        AndroidEmulatorControlEndpoint(
            processID: 1, avdName: "Nowhere", port: 1, token: "t", avdDirectory: nil, arguments: [])
    }

    @Test("close() ends open streams and returns; calls after it fail as closed")
    func closeEndsStreams() async throws {
        let connection = try AndroidEmulatorConnection(endpoint: Self.unreachable(), timeout: .seconds(2))
        let frames = connection.screenFrames(format: .rgb888)
        let postures = connection.postureChanges()
        let drain = Task {
            var ended = 0
            do { for try await _ in frames {} } catch {}
            ended += 1
            do { for try await _ in postures {} } catch {}
            ended += 1
            return ended
        }
        try await withTimeout(.seconds(10)) { await connection.close() }
        #expect(try await withTimeout(.seconds(10)) { await drain.value } == 2)
        await #expect(throws: TrailError.self) { _ = try await connection.hingeAngle() }
        var closedStreamFailed = false
        do { for try await _ in connection.screenFrames(format: .rgb888) {} } catch { closedStreamFailed = true }
        #expect(closedStreamFailed)
        await connection.close()
    }

    @Test("A unary call to an Emulator that is not there fails with a Trail transport error")
    func unreachableCall() async throws {
        let connection = try AndroidEmulatorConnection(endpoint: Self.unreachable(), timeout: .seconds(2))
        do {
            _ = try await connection.gpsFix()
            Issue.record("expected a failure")
        } catch let error as TrailError {
            #expect(error.code == .hostTransportUnavailable || error.code == .timeout)
        }
        try await withTimeout(.seconds(10)) { await connection.close() }
    }

    @Test("withConnection closes after the body, also when it throws")
    func scopedConnection() async throws {
        struct Boom: Error {}
        await #expect(throws: Boom.self) {
            try await AndroidEmulatorConnection.withConnection(endpoint: Self.unreachable()) { _ in throw Boom() }
        }
    }
}

private struct TimedOut: Error {}

private func withTimeout<T: Sendable>(
    _ limit: Duration,
    _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: limit)
            throw TimedOut()
        }
        let first = try await group.next()!
        group.cancelAll()
        return first
    }
}

/// Every kind of call on ONE connection of a running Trail-started Emulator, read-only:
/// `TRAIL_LIVE_ANDROID_EMULATOR_SERIAL=emulator-5570 swift test --filter AndroidEmulatorConnectionLive`.
private let liveSerial = ProcessInfo.processInfo.environment["TRAIL_LIVE_ANDROID_EMULATOR_SERIAL"]

@Suite("Android Emulator connection live (read-only)", .enabled(if: liveSerial != nil), .serialized)
struct AndroidEmulatorConnectionLiveTests {
    @Test("Stream, screenshot, environment, GPS and notifications share one TCP connection")
    func oneConnection() async throws {
        let serial = try #require(liveSerial)
        let endpoint = try #require(AndroidEmulatorControlEndpointLocator.endpoint(serial: serial))
        let connection = try AndroidEmulatorConnection(endpoint: endpoint, timeout: .seconds(10))
        let frames = connection.screenFrames(format: .rgb888, maximumWidth: 720, maximumHeight: 1600)
        let streaming = Task {
            var count = 0
            for try await frame in frames where !frame.isEmpty {
                count += 1
                if count == 1 { break }
            }
            return count
        }
        let notifications = connection.postureChanges()
        let watching = Task { for try await _ in notifications {} }
        let shot = try await connection.screenshot(format: .png)
        let environment = try await connection.environment()
        let fix = try await connection.gpsFix()
        let cameras = try await connection.hostCameras()
        #expect(shot.format == .png && !shot.isEmpty)
        #expect(try await streaming.value == 1, "the stream delivers the current screen on subscribe")
        let sockets = Self.establishedConnections(toPort: endpoint.port)
        print("emulator-connection-live shot=\(shot.pixels.count)B env=\(environment.count) gps=\(fix) cameras=\(cameras.count) tcp=\(sockets)")
        #expect(sockets == 1)
        await connection.close()
        _ = await watching.result
    }

    /// ESTABLISHED TCP connections from this process to the Emulator's gRPC port.
    private static func establishedConnections(toPort port: Int) -> Int {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-a", "-p", "\(getpid())", "-iTCP:\(port)", "-sTCP:ESTABLISHED", "-n", "-P", "-F", "n"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try? process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return output.split(separator: "\n").filter { $0.hasPrefix("n") && $0.contains("->") }.count
    }
}
