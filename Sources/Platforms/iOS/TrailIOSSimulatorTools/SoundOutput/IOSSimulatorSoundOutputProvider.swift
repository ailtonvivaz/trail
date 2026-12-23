import Foundation
import Synchronization
import TrailIOSSimulator
import TrailRuntime
import TrailTools

/// Routes a simulator's output on the Mac. Silence is Trail No Sound, the driver's output nobody hears:
/// recordings read the simulator's processes, so they keep the sound.
public final class IOSSimulatorSoundOutputProvider: SoundOutputProvider {
    private let route: @Sendable (String) -> IOSSimulatorSoundRoute
    private let hasDriver: @Sendable () -> Bool
    /// Simulators playing into the silent output, where the driver reports their level.
    private let silenced = Mutex<Set<DeviceID>>([])

    public convenience init() {
        self.init(route: IOSSimulatorSoundRoute.simulator(udid:), hasDriver: { TrailMicrophoneDriver.silentDevice() != nil })
    }

    init(route: @escaping @Sendable (String) -> IOSSimulatorSoundRoute, hasDriver: @escaping @Sendable () -> Bool) {
        self.route = route
        self.hasDriver = hasDriver
    }

    public func support(for deviceID: DeviceID) async -> SoundOutputSupport {
        SoundOutputSupport(needsDriver: !hasDriver())
    }

    public func apply(
        _ destination: SoundOutputDestination, route saved: SoundOutputRoute?, deviceID: DeviceID
    ) async throws -> SoundOutputRoute? {
        // Nothing of Trail's on the device: its output is not Trail's to touch.
        if destination == .original, saved == nil { return nil }
        let simulator = route(deviceID.nativeIdentifier)
        let current = try await simulator.current()
        // Someone chose another output after Trail did: that is the one to go back to.
        let original = if let saved, saved.selected == current { saved.original } else { current }
        let wanted = switch destination {
        case .original: original
        case .system: IOSSimulatorSoundRoute.systemDefault
        case let .device(id): id
        case .silent: TrailMicrophoneDriver.silentUID
        }
        if current != wanted { try await simulator.select(wanted) }
        silenced.withLock {
            if destination == .silent { $0.insert(deviceID) } else { $0.remove(deviceID) }
        }
        // The silent output left by a Trail that lost track of it is nobody's choice.
        let back = original == TrailMicrophoneDriver.silentUID ? IOSSimulatorSoundRoute.systemDefault : original
        return destination == .original ? nil : SoundOutputRoute(original: back, selected: wanted)
    }

    public func stopped(deviceID: DeviceID) async {
        silenced.withLock { _ = $0.remove(deviceID) }
    }

    /// Core Audio has no notification for a level: it is read while someone listens, ten times a second
    /// while there is sound and less often when there is none.
    public func activity(deviceID: DeviceID) -> AsyncStream<SoundOutputActivity> {
        let (stream, sink) = AsyncStream<SoundOutputActivity>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let reader = Task.detached { [weak self] in
            var processes: IOSSimulatorSoundProcesses?
            while !Task.isCancelled, let self {
                let udid = deviceID.nativeIdentifier
                if processes?.isRunning(udid: udid) != true { processes = IOSSimulatorSoundProcesses(udid: udid) }
                let reading = read(deviceID, processes)
                sink.yield(reading)
                let quiet = (reading.heardAgo ?? .infinity) > 2
                do {
                    try await Task.sleep(for: reading.level == nil ? .seconds(1) : quiet ? .milliseconds(300) : .milliseconds(100))
                } catch {
                    break // Nobody listens any more.
                }
            }
            sink.finish()
        }
        sink.onTermination = { _ in reader.cancel() }
        return stream
    }

    private func read(_ deviceID: DeviceID, _ processes: IOSSimulatorSoundProcesses?) -> SoundOutputActivity {
        guard let processes else { return SoundOutputActivity() }
        guard silenced.withLock({ $0.contains(deviceID) }) else {
            // Heard on the Mac: its level would need the recording permission, that it plays does not.
            return SoundOutputActivity(heardAgo: processes.isPlaying() ? 0 : nil)
        }
        let levels = TrailMicrophoneDriver.silentLevels().filter { processes.contains($0.pid) }
        return SoundOutputActivity(level: levels.map(\.peak).max() ?? 0, heardAgo: levels.map(\.heardAgo).min())
    }
}
