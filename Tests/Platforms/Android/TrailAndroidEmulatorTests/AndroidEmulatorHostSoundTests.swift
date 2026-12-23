import Testing
@testable import TrailAndroidEmulator

@Suite("Emulator host sound")
struct AndroidEmulatorHostSoundTests {
    @Test("An emulator starts silent on the Mac and names the Trail that plays it")
    func environment() {
        #expect(AndroidEmulatorHostSound.environment(owner: "/data", base: ["PATH": "/bin", "QEMU_AUDIO_DRV": "coreaudio"])
            == ["PATH": "/bin", "QEMU_AUDIO_DRV": "none", "TRAIL_SOUND_OWNER": "/data"])
    }

    @Test("Only the Trail that started it plays it", arguments: [("/data", true), ("/dat", false), ("/data/other", false)])
    func ownership(owner: String, isPlayed: Bool) {
        let bytes = Array("emulator\0-avd\0Pixel\0PATH=/bin\0TRAIL_SOUND_OWNER=/data\0".utf8)
        #expect(AndroidEmulatorHostSound.isPlayed(by: owner, argumentsAndEnvironment: bytes) == isPlayed)
    }
}
