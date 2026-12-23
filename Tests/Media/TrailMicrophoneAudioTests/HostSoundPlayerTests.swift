#if os(macOS)
import CoreAudio
import Foundation
import Testing
@testable import TrailMicrophoneAudio

/// A Mac with no output, such as some build machines, has nothing to play on.
private var hasOutput: Bool {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0
    )
    var device = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
    return status == noErr && device != kAudioObjectUnknown
}

@Suite("Host sound player", .timeLimit(.minutes(1)))
struct HostSoundPlayerTests {
    /// Plays silence, so nobody hears the test.
    @Test("Plays again after a pause closed the output", .enabled(if: hasOutput))
    func afterPause() async {
        let (played, sink) = AsyncStream<Void>.makeStream()
        let player = HostSoundPlayer(output: nil, idleTime: 0.1) { sink.yield() }
        let packet = Data(count: 48_000 * 4 / 50)
        var reports = played.makeAsyncIterator()
        for _ in 0..<2 {
            for _ in 0..<3 { player.play(packet) }
            for _ in 0..<3 { _ = await reports.next() }
            // Longer than the idle time: the output closes.
            try? await Task.sleep(for: .milliseconds(300))
        }
        player.stop()
    }
}
#endif
