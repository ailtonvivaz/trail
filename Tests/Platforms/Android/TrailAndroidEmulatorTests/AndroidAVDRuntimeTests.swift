import Foundation
import Testing

@testable import TrailAndroidEmulator

@Suite("Android AVD runtime label")
struct AndroidAVDRuntimeTests {
    @Test("The target API names the Android version, like an iOS runtime")
    func labels() throws {
        #expect(AndroidAVDRuntime.label(apiLevel: 36) == "Android 16 (API 36)")
        #expect(AndroidAVDRuntime.label(apiLevel: 33) == "Android 13 (API 33)")
        #expect(AndroidAVDRuntime.label(apiLevel: 40) == "Android (API 40)")
        #expect(AndroidAVDRuntime.apiLevel(inConfig: "abi.type=arm64-v8a\ntarget=android-36\n") == 36)
        #expect(AndroidAVDRuntime.apiLevel(inConfig: "image.sysdir.1=system-images/android-34/google_apis/arm64-v8a/\n") == 34)
        #expect(AndroidAVDRuntime.apiLevel(inConfig: "hw.lcd.width=1080\n") == nil)
    }

    @Test("An AVD read from disk shows its version; an unreadable one is just Android")
    func readsConfig() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("avd-runtime-\(UUID().uuidString)", isDirectory: true)
        let avd = directory.appendingPathComponent("Pixel.avd", isDirectory: true)
        try FileManager.default.createDirectory(at: avd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("target=android-35\n".utf8).write(to: avd.appendingPathComponent("config.ini"))

        #expect(AndroidAVDRuntime.label(forAVDName: "Pixel", in: directory) == "Android 15 (API 35)")
        #expect(AndroidAVDRuntime.label(forAVDName: "Missing", in: directory) == "Android")
    }

    @Test("The AVD's hardware profile is its hardware model; an AVD without one has none")
    func hardwareModel() throws {
        #expect(AndroidAVDRuntime.hardwareModel(inConfig: "hw.device.manufacturer=Google\nhw.device.name=pixel_9_pro_fold\n") == "pixel_9_pro_fold")
        #expect(AndroidAVDRuntime.hardwareModel(inConfig: "hw.device.name=\n") == nil)
        #expect(AndroidAVDRuntime.hardwareModel(inConfig: "target=android-36\n") == nil)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("avd-model-\(UUID().uuidString)", isDirectory: true)
        let avd = directory.appendingPathComponent("Fold.avd", isDirectory: true)
        try FileManager.default.createDirectory(at: avd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("target=android-36\nhw.device.name = pixel_9_pro_fold\n".utf8).write(to: avd.appendingPathComponent("config.ini"))
        #expect(AndroidAVDRuntime.hardwareModel(forAVDName: "Fold", in: directory) == "pixel_9_pro_fold")
        #expect(AndroidAVDRuntime.hardwareModel(forAVDName: "Missing", in: directory) == nil)
    }
}
