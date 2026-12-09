import Foundation
import Synchronization
import Testing
import TrailIOSDevice
import TrailIOSDeviceIDevice
import TrailRuntime

/// Real-device probe of one generation over the FFI (I1-c smoke, not a unit test): opens it, times
/// pings and prints every event the library pushes. Opt-in: TRAIL_IDEVICE_PROBE_UDID.
/// TRAIL_IDEVICE_PROBE_TRANSPORT = usb | network (default usb); TRAIL_IDEVICE_PROBE_WATCH = seconds
/// to keep the generation open, printing lock changes and the tunnel loss (pull the cable, lock).
/// TRAIL_IDEVICE_PROBE_STREAM = seconds of the VIDEO-ONLY screen stream (I1-d): prints the media status
/// before and after, access units per second, keyframes and bytes, and stops our own session at the end.
@Suite("I1-c generation probe (real device, opt-in)")
struct GenerationProbeTests {
    static let env = ProcessInfo.processInfo.environment
    static var udid: String? { env["TRAIL_IDEVICE_PROBE_UDID"] }
    static var transport: DeviceTransport { env["TRAIL_IDEVICE_PROBE_TRANSPORT"] == "network" ? .network : .usb }

    /// Also appended to TRAIL_IDEVICE_PROBE_LOG when set: `swift test` holds stdout until the end,
    /// and a guided smoke needs to read each step as it happens.
    static func log(_ text: String) {
        let line = "PROBE \(String(format: "%.3f", Date().timeIntervalSince1970)) \(text)"
        print(line)
        fflush(stdout)
        guard let path = env["TRAIL_IDEVICE_PROBE_LOG"] else { return }
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        }
    }

    @Test("open, ping, watch events, close", .enabled(if: udid != nil))
    func probe() async throws {
        let udid = try #require(Self.udid)
        let started = ContinuousClock.now
        let generation = try await IDeviceGenerationOpener().open(udid: udid, transport: Self.transport) { event in
            Self.log("event \(event)")
        }
        Self.log("open \(ContinuousClock.now - started) -> \(generation.info.transport) rsd=\(generation.info.rsdPort) "
            + "services=\(generation.info.services.count) lock=\(String(describing: generation.lockState()))")

        do {
            try await Self.exercise(generation)
        } catch {
            await generation.close()
            throw error
        }
        let closing = ContinuousClock.now
        await generation.close()
        Self.log("close \(ContinuousClock.now - closing)")
    }

    private static func exercise(_ generation: any IOSDeviceGeneration) async throws {
        var times: [Duration] = []
        for _ in 0 ..< 10 {
            let ping = ContinuousClock.now
            try await generation.ping()
            times.append(ContinuousClock.now - ping)
        }
        Self.log("ping p50=\(times.sorted()[5]) max=\(times.max()!)")

        if let seconds = Double(env["TRAIL_IDEVICE_PROBE_STREAM"] ?? "") {
            try await probeStream(generation, seconds: seconds)
        }

        if let seconds = Double(env["TRAIL_IDEVICE_PROBE_WATCH"] ?? "") {
            let end = ContinuousClock.now + .seconds(seconds)
            var lastAlive = true
            while ContinuousClock.now < end {
                if generation.isAlive != lastAlive {
                    lastAlive = generation.isAlive
                    Self.log("alive=\(lastAlive) lock=\(String(describing: generation.lockState()))")
                }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private final class StreamCounters: Sendable {
        private struct State {
            var units = 0
            var keyframes = 0
            var bytes = 0
            var parameterSets = 0
            var visible: IOSDevicePixelSize?
        }

        private let state = Mutex(State())

        func record(_ event: IOSDeviceStreamEvent) {
            switch event {
            case let .parameterSets(_, _, _, visible):
                state.withLock {
                    $0.parameterSets += 1
                    $0.visible = visible
                }
            case let .codecConfiguration(_, _, visible):
                state.withLock {
                    $0.parameterSets += 1
                    $0.visible = visible
                }
            case let .accessUnit(data, isSync, _):
                state.withLock {
                    $0.units += 1
                    $0.bytes += data.count
                    if isSync { $0.keyframes += 1 }
                }
            case let .stalled(detail), let .ended(detail), let .issue(detail):
                GenerationProbeTests.log("stream event \(event) \(detail)")
            }
        }

        var summary: String {
            state.withLock {
                "units=\($0.units) keyframes=\($0.keyframes) bytes=\($0.bytes) parameterSets=\($0.parameterSets) "
                    + "visible=\(String(describing: $0.visible))"
            }
        }
    }

    private static func probeStream(_ generation: any IOSDeviceGeneration, seconds: Double) async throws {
        let before = try await generation.mediaStatus()
        Self.log("media status before: \(before)")
        let session = UUID()
        let counters = StreamCounters()
        let opened = ContinuousClock.now
        let stream = try await generation.openStream(clientSessionID: session, timeout: .seconds(30)) { event in
            counters.record(event)
        }
        Self.log("stream open \(ContinuousClock.now - opened) session=\(session)")
        // A keyframe request every 5 s: the summary's keyframe count shows whether the device answers it.
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now + .seconds(5) < end {
            try await Task.sleep(for: .seconds(5))
            stream.requestKeyframe()
            Self.log("keyframe requested: \(counters.summary)")
        }
        try await Task.sleep(until: end)
        Self.log("stream \(seconds) s: \(counters.summary)")
        let closing = ContinuousClock.now
        try await stream.close()
        Self.log("stream close \(ContinuousClock.now - closing)")
        let after = try await generation.mediaStatus()
        Self.log("media status after: \(after)")
    }
}
