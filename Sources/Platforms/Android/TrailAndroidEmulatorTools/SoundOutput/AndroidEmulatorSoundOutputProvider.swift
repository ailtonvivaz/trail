#if os(macOS)
import Foundation
import Synchronization
import TrailAndroidEmulator
import TrailAndroidEmulatorControl
import TrailLogging
import TrailRuntime
import TrailTools

/// Something that plays 48 kHz stereo signed 16-bit PCM on the Mac.
public protocol SoundPlaying: Sendable {
    func play(_ pcm: Data)
    func stop()
}

/// Plays an Emulator's sound on the Mac, on the output the person chose or nowhere. The Emulator is started
/// without an output of its own (`AndroidEmulatorHostSound`) and sends its sound over gRPC, which recordings
/// also read: silence here never reaches them, and the device's own volume is never touched.
public final class AndroidEmulatorSoundOutputProvider: SoundOutputProvider {
    typealias Packets = @Sendable (DeviceID) async throws -> AsyncThrowingStream<Data, any Error>

    private final class Device: Sendable {
        struct State {
            var destination: SoundOutputDestination?
            var player: (any SoundPlaying)?
            var listener: Task<Void, Never>?
            var meter = SoundOutputMeter()
        }

        let state = Mutex(State())
    }

    private static let logger = TrailLogger(.android, "sound-output")
    private let isOwned: @Sendable (DeviceID) -> Bool
    private let packets: Packets
    /// Opens an output by its ID, the Mac's current one for nil.
    private let makePlayer: @Sendable (String?) -> any SoundPlaying
    private let clock: any RuntimeClock
    private let devices = Mutex<[DeviceID: Device]>([:])

    /// `owner` is the name the launcher starts Emulators with.
    public convenience init(owner: String, player: @escaping @Sendable (String?) -> any SoundPlaying) {
        self.init(
            isOwned: { deviceID in
                AndroidEmulatorControlEndpointLocator.endpoint(avdName: deviceID.nativeIdentifier)
                    .map { AndroidEmulatorHostSound.isPlayed(by: owner, processID: $0.processID) } ?? true
            },
            packets: Self.emulatorPackets,
            player: player
        )
    }

    init(
        isOwned: @escaping @Sendable (DeviceID) -> Bool,
        packets: @escaping Packets,
        player: @escaping @Sendable (String?) -> any SoundPlaying,
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.isOwned = isOwned
        self.packets = packets
        makePlayer = player
        self.clock = clock
    }

    public func support(for deviceID: DeviceID) async -> SoundOutputSupport {
        SoundOutputSupport(unsupported: isOwned(deviceID) ? nil : .startedOutsideTrail)
    }

    public func apply(
        _ destination: SoundOutputDestination, route: SoundOutputRoute?, deviceID: DeviceID
    ) async throws -> SoundOutputRoute? {
        let device = devices.withLock { devices in
            let device = devices[deviceID] ?? Device()
            devices[deviceID] = device
            return device
        }
        let player: (any SoundPlaying)? = switch destination {
        case .original, .system: makePlayer(nil)
        case let .device(id): makePlayer(id)
        case .silent: nil
        }
        let old = device.state.withLock { state in
            defer { state.player = player; state.destination = destination }
            if state.listener == nil {
                state.listener = Task { [weak self] in await self?.follow(deviceID, device) }
            }
            return state.player
        }
        old?.stop()
        return nil // The Emulator keeps nothing: its sound plays only while Trail plays it.
    }

    public func stopped(deviceID: DeviceID) async {
        guard let device = devices.withLock({ $0.removeValue(forKey: deviceID) }) else { return }
        let (listener, player) = device.state.withLock { state in
            defer { state.listener = nil; state.player = nil }
            return (state.listener, state.player)
        }
        listener?.cancel()
        player?.stop()
    }

    public func activity(deviceID: DeviceID) -> AsyncStream<SoundOutputActivity> {
        let (stream, sink) = AsyncStream<SoundOutputActivity>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let device = devices.withLock { $0[deviceID] }
        guard let device else {
            sink.yield(SoundOutputActivity())
            sink.finish()
            return stream
        }
        let clock = clock
        let reader = Task {
            repeat {
                let now = clock.now()
                sink.yield(device.state.withLock { $0.meter.reading(at: now) })
                do {
                    try await clock.sleep(for: .milliseconds(100))
                } catch {
                    break // Nobody listens any more.
                }
            } while !Task.isCancelled
            sink.finish()
        }
        sink.onTermination = { _ in reader.cancel() }
        return stream
    }

    /// Reads the device's sound until it stops. The endpoint may not be there yet while the device boots,
    /// and ends when it restarts: both try again.
    private func follow(_ deviceID: DeviceID, _ device: Device) async {
        while !Task.isCancelled {
            do {
                for try await pcm in try await packets(deviceID) {
                    let now = clock.now()
                    let player = device.state.withLock { state in
                        state.meter.hear(pcm, at: now)
                        return state.player
                    }
                    player?.play(pcm)
                }
            } catch {
                Self.logger.debug("A device's sound is not available now", ["error.type": .type(of: error)])
            }
            do {
                try await clock.sleep(for: .seconds(2))
            } catch {
                return // The device stopped.
            }
        }
    }

    private static func emulatorPackets(_ deviceID: DeviceID) async throws -> AsyncThrowingStream<Data, any Error> {
        guard let endpoint = AndroidEmulatorControlEndpointLocator.endpoint(avdName: deviceID.nativeIdentifier) else {
            throw TrailError(code: .deviceNotReady, message: "The emulator is still starting.", retryable: true)
        }
        let connection = try AndroidEmulatorConnection(endpoint: endpoint)
        let (stream, sink) = AsyncThrowingStream<Data, any Error>.makeStream()
        let relay = Task {
            do {
                for try await packet in connection.audioPackets() { sink.yield(packet.pcm) }
                sink.finish()
            } catch {
                sink.finish(throwing: error)
            }
            await connection.close()
        }
        sink.onTermination = { _ in relay.cancel() }
        return stream
    }
}

/// The level of a device's PCM and when it was last audible.
struct SoundOutputMeter: Sendable {
    /// Below this nobody hears it. The same threshold as the simulators' silent output.
    private static let audible = 0.001
    private static let window: UInt64 = 200_000_000
    private var peak = 0.0
    private var peakAt: UInt64 = 0
    private var heardAt: UInt64?

    mutating func hear(_ pcm: Data, at now: UInt64) {
        let loudest = pcm.withUnsafeBytes { raw in
            stride(from: 0, to: raw.count - raw.count % 2, by: 2).reduce(0) {
                max($0, Int(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $1, as: Int16.self))).magnitude)
            }
        }
        let level = Double(loudest) / 32_768
        if level >= peak || now - peakAt > Self.window { peak = level; peakAt = now }
        if level >= Self.audible { heardAt = now }
    }

    func reading(at now: UInt64) -> SoundOutputActivity {
        SoundOutputActivity(
            level: now >= peakAt && now - peakAt <= Self.window ? peak : 0,
            heardAgo: heardAt.map { now > $0 ? Double(now - $0) / 1_000_000_000 : 0 }
        )
    }
}
#endif
