import Foundation
import Testing
import TrailAndroidShared

@testable import TrailAndroidEmulator

@Suite("Android platform setup AVD writer")
struct AndroidPlatformSetupAVDWriterTests {
    private func spec(skin: URL? = nil) -> AndroidAVDSpec {
        AndroidAVDSpec(
            name: "Trail_Pixel_9", displayName: "Pixel 9", apiLevel: 36, tag: "google_apis",
            abi: "arm64-v8a", profileID: "pixel_9", screenWidth: 1080, screenHeight: 2424,
            density: 420, ramMB: 4096, dataPartition: "6G", skinPath: skin)
    }

    @Test func writesExactFilesWithSkin() throws {
        let home = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let skin = URL(fileURLWithPath: "/sdk/skins/pixel_9", isDirectory: true)
        let name = try AndroidAVDWriter(avdHome: home).write(spec(skin: skin))
        #expect(name == "Trail_Pixel_9")

        let pointer = try String(contentsOf: home.appendingPathComponent("Trail_Pixel_9.ini"), encoding: .utf8)
        #expect(
            pointer
                == """
                avd.ini.encoding=UTF-8
                path=\(home.appendingPathComponent("Trail_Pixel_9.avd").path)
                path.rel=avd/Trail_Pixel_9.avd
                target=android-36

                """)
        let config = try String(
            contentsOf: home.appendingPathComponent("Trail_Pixel_9.avd/config.ini"), encoding: .utf8)
        #expect(
            config
                == """
                AvdId=Trail_Pixel_9
                avd.ini.displayname=Pixel 9
                avd.ini.encoding=UTF-8
                PlayStore.enabled=false
                abi.type=arm64-v8a
                hw.cpu.arch=arm64
                hw.cpu.ncore=4
                hw.ramSize=4096
                disk.dataPartition.size=6G
                image.sysdir.1=system-images/android-36/google_apis/arm64-v8a/
                tag.id=google_apis
                tag.display=Google APIs
                target=android-36
                hw.lcd.width=1080
                hw.lcd.height=2424
                hw.lcd.density=420
                hw.keyboard=yes
                hw.gpu.enabled=yes
                hw.gpu.mode=auto
                hw.audioInput=no
                hw.audioOutput=yes
                fastboot.forceColdBoot=no
                hw.device.name=pixel_9
                hw.device.manufacturer=Google
                skin.name=pixel_9
                skin.path=/sdk/skins/pixel_9
                showDeviceFrame=yes

                """)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: home.path).filter { $0.hasPrefix(".") }
        #expect(leftovers.isEmpty)
    }

    // Regression: an AVD Trail wrote had no audio output, so `--device-sound on` recorded only silence.
    @Test("An AVD Trail writes has audio output on and audio input off")
    func writesAudioOutputOn() throws {
        let home = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try AndroidAVDWriter(avdHome: home).write(spec())
        let config = try String(
            contentsOf: home.appendingPathComponent("Trail_Pixel_9.avd/config.ini"), encoding: .utf8)
        let lines = Set(config.split(separator: "\n").map(String.init))
        #expect(lines.contains("hw.audioOutput=yes"))
        #expect(lines.contains("hw.audioInput=no"))
        #expect(!lines.contains("hw.audioOutput=no"))
    }

    @Test func noSkinVariantHidesFrame() throws {
        let home = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try AndroidAVDWriter(avdHome: home).write(spec())
        let config = try String(
            contentsOf: home.appendingPathComponent("Trail_Pixel_9.avd/config.ini"), encoding: .utf8)
        #expect(config.hasSuffix("hw.device.manufacturer=Google\nshowDeviceFrame=no\n"))
        #expect(!config.contains("skin."))
    }

    @Test func collisionAppendsSuffix() throws {
        let home = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let writer = AndroidAVDWriter(avdHome: home)
        #expect(try writer.write(spec()) == "Trail_Pixel_9")
        #expect(try writer.write(spec()) == "Trail_Pixel_9_2")
        #expect(try writer.write(spec()) == "Trail_Pixel_9_3")
        let config = try String(
            contentsOf: home.appendingPathComponent("Trail_Pixel_9_2.avd/config.ini"), encoding: .utf8)
        #expect(config.contains("AvdId=Trail_Pixel_9_2\n"))
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent("Trail_Pixel_9_3.ini").path))
    }

    @Test func skinFetchFailureReturnsNil() async {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        let fetcher = AndroidSkinFetcher(
            fetch: { _ in throw URLError(.notConnectedToInternet) }, executor: SetupFakeExecutor())
        #expect(await fetcher.fetchSkin(profile: "pixel_9", sdkRoot: sdk) == nil)
        #expect(!FileManager.default.fileExists(atPath: sdk.appendingPathComponent("skins/pixel_9").path))
    }

    @Test func skinWithoutLayoutReturnsNil() async {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        let fetcher = AndroidSkinFetcher(fetch: { _ in Data([1, 2]) }, executor: SetupFakeExecutor())
        #expect(await fetcher.fetchSkin(profile: "pixel_9", sdkRoot: sdk) == nil)
    }

    @Test func skinFetchInstallsFolderAndSkipsWhenPresent() async {
        let sdk = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: sdk) }
        let executor = SetupFakeExecutor()
        executor.onExtract = { _, directory in
            try "layout".write(
                to: URL(fileURLWithPath: directory).appendingPathComponent("layout"),
                atomically: true, encoding: .utf8)
        }
        let fetcher = AndroidSkinFetcher(fetch: { _ in Data([1]) }, executor: executor)
        let first = await fetcher.fetchSkin(profile: "pixel_9", sdkRoot: sdk)
        #expect(first?.lastPathComponent == "pixel_9")
        #expect(FileManager.default.fileExists(atPath: sdk.appendingPathComponent("skins/pixel_9/layout").path))

        let failing = AndroidSkinFetcher(
            fetch: { _ in throw URLError(.timedOut) }, executor: SetupFakeExecutor())
        #expect(await failing.fetchSkin(profile: "pixel_9", sdkRoot: sdk) != nil)
    }
}
