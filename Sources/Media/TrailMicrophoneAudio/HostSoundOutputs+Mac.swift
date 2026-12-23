import CoreAudio
import Foundation
import TrailTools

public extension HostSoundOutputs {
    /// The Mac's outputs as macOS names them, without `excluded` IDs.
    static func mac(excluding excluded: Set<String>) -> HostSoundOutputs {
        HostSoundOutputs(
            outputs: {
                CoreAudioDevices.devices().compactMap { device in
                    guard CoreAudioDevices.hasStreams(device, kAudioObjectPropertyScopeOutput),
                          let uid = CoreAudioDevices.string(device, kAudioDevicePropertyDeviceUID),
                          !excluded.contains(uid) else { return nil }
                    return SoundOutputDevice(
                        id: uid, name: CoreAudioDevices.string(device, kAudioObjectPropertyName) ?? uid,
                        isShared: CoreAudioDevices.isBluetooth(device)
                    )
                }
            },
            defaultOutput: {
                CoreAudioDevices.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
                    .flatMap { CoreAudioDevices.string($0, kAudioDevicePropertyDeviceUID) }
            },
            changes: {
                let (stream, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let watch = HostAudioDeviceWatch(defaultDevice: kAudioHardwarePropertyDefaultOutputDevice) { sink.yield() }
                sink.onTermination = { _ in watch.stop() }
                return stream
            },
            claim: { id in
                // macOS gives this Mac the headphones when one of its own processes plays on them, silence included.
                let player = HostSoundPlayer(output: id)
                player.play(Data(count: 48_000 * 4 / 2))
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { player.stop() }
            }
        )
    }
}
