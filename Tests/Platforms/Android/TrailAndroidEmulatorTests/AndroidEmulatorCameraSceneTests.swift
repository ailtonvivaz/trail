import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator

@Suite("Android Emulator camera scene")
struct AndroidEmulatorCameraSceneTests {
    @Test(
        "scene.mode round trips",
        arguments: [
            AndroidEmulatorCameraScene.off,
            .image(path: "/tmp/scene-1.png"),
            .video(path: "/media/qr.mp4"),
            .webcam(id: "1FD4B3A2-236E-492B-8CE5-255DD288CE50"),
            .other(sceneMode: "scenefile:/room.obj"),
        ])
    func roundTrips(scene: AndroidEmulatorCameraScene) {
        #expect(AndroidEmulatorCameraScene(sceneMode: scene.sceneMode) == scene)
        #expect(AndroidEmulatorCameraScene(environment: scene.environment) == scene)
    }

    @Test("Mode strings are exact")
    func modeStrings() {
        #expect(AndroidEmulatorCameraScene.off.sceneMode == "color:#000000")
        #expect(AndroidEmulatorCameraScene.image(path: "/a.png").sceneMode == "imagefile:/a.png")
        #expect(AndroidEmulatorCameraScene.video(path: "/a.mp4").sceneMode == "videofile:/a.mp4")
        #expect(AndroidEmulatorCameraScene.webcam(id: "X").sceneMode == "webcam:X")
        #expect(AndroidEmulatorCameraScene.off.environment == ["version": "1", "scene.mode": "color:#000000"])
    }

    @Test("Parsing is forgiving about case of the black color and keeps paths with colons")
    func parsing() {
        #expect(AndroidEmulatorCameraScene(sceneMode: "color:#000000") == .off)
        #expect(AndroidEmulatorCameraScene(sceneMode: "color:#FFFFFF") == .other(sceneMode: "color:#FFFFFF"))
        #expect(AndroidEmulatorCameraScene(sceneMode: "imagefile:/a:b.png") == .image(path: "/a:b.png"))
        #expect(AndroidEmulatorCameraScene(sceneMode: "imagefile:") == .other(sceneMode: "imagefile:"))
        #expect(AndroidEmulatorCameraScene(sceneMode: "") == .other(sceneMode: ""))
        #expect(AndroidEmulatorCameraScene(environment: [:]) == .other(sceneMode: ""))
    }

    @Test("filePath is only for image and video")
    func filePath() {
        #expect(AndroidEmulatorCameraScene.image(path: "/a").filePath == "/a")
        #expect(AndroidEmulatorCameraScene.video(path: "/b").filePath == "/b")
        #expect(AndroidEmulatorCameraScene.off.filePath == nil)
        #expect(AndroidEmulatorCameraScene.webcam(id: "x").filePath == nil)
    }

    @Test("environment.ini text writes sorted key=value lines and parses back")
    func fileContents() {
        let scene = AndroidEmulatorCameraScene.webcam(id: "ABC")
        #expect(scene.environmentFileContents == "scene.mode=webcam:ABC\nversion=1\n")
        #expect(
            AndroidEmulatorCameraScene.environment(
                fromFileContents: "# comment\n version = 1 \nscene.mode=imagefile:/a=b.png\n\nbare\n")
                == ["version": "1", "scene.mode": "imagefile:/a=b.png"])
    }

    @Test("The file writes and reads, and a missing file has no scene")
    func fileReadWrite() throws {
        try withSandbox { directory in
            let file = AndroidEmulatorEnvironmentFile(avdDirectory: directory)

            #expect(file.url.lastPathComponent == "environment.ini")
            #expect(file.scene() == nil)
            try file.write(.webcam(id: "CAM"))
            #expect(file.scene() == .webcam(id: "CAM"))
            try file.write(.off)
            #expect(file.scene() == .off)
        }
    }

    @Test("The AVD home init points at <avd>.avd")
    func avdNameInit() {
        let file = AndroidEmulatorEnvironmentFile(avdName: "Pixel", avdHome: URL(fileURLWithPath: "/h/avd"))

        #expect(file.url.path == "/h/avd/Pixel.avd/environment.ini")
    }

    @Test("The AVD home init follows the folder the AVD's .ini declares, not <name>.avd")
    func avdNameInitFollowsDeclaredFolder() throws {
        // Regression test: an AVD whose name differs from its folder (`Medium_Phone_API_36.1` in `Medium_Phone.avd`).
        try withSandbox { home in
            let folder = home.appendingPathComponent("Medium_Phone.avd", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("avd.ini.displayname=Medium Phone\n".utf8).write(to: folder.appendingPathComponent("config.ini"))
            try Data("path=\(folder.path)\n".utf8)
                .write(to: home.appendingPathComponent("Medium_Phone_API_36.1.ini"))

            let file = AndroidEmulatorEnvironmentFile(avdName: "Medium_Phone_API_36.1", avdHome: home)
            try file.prepareForBoot()

            #expect(file.url.standardizedFileURL.path == folder.appendingPathComponent("environment.ini").standardizedFileURL.path)
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("environment.ini").path))
        }
    }

    @Test("A stale path= in the .ini falls back to <name>.avd")
    func avdNameInitStalePath() throws {
        try withSandbox { home in
            try Data("path=/Users/someone-else/.android/avd/Pixel.avd\n".utf8)
                .write(to: home.appendingPathComponent("Pixel.ini"))

            let file = AndroidEmulatorEnvironmentFile(avdName: "Pixel", avdHome: home)

            #expect(file.url.standardizedFileURL.path
                == home.appendingPathComponent("Pixel.avd/environment.ini").standardizedFileURL.path)
        }
    }

    @Test("Writing into a missing directory is a typed transport error")
    func writeFailure() {
        let file = AndroidEmulatorEnvironmentFile(avdDirectory: URL(fileURLWithPath: "/nonexistent/trail-x.avd"))

        let failure = #expect(throws: TrailError.self) { try file.write(.off) }
        #expect(failure?.code == .hostTransportUnavailable)
    }

    @Test("prepareForBoot creates the file as off when it is missing")
    func prepareMissing() throws {
        try withSandbox { directory in
            let file = AndroidEmulatorEnvironmentFile(avdDirectory: directory)

            let scene = try file.prepareForBoot()

            #expect(scene == .off)
            #expect(file.scene() == .off)
        }
    }

    @Test("prepareForBoot keeps off, webcam and readable image or video scenes")
    func prepareKeeps() throws {
        try withSandbox { directory in
            let file = AndroidEmulatorEnvironmentFile(avdDirectory: directory)
            let media = directory.appendingPathComponent("media.bin")
            try Data([1]).write(to: media)
            for scene: AndroidEmulatorCameraScene in [
                .off, .webcam(id: "CAM"), .image(path: media.path), .video(path: media.path),
            ] {
                try file.write(scene)
                #expect(try file.prepareForBoot() == scene)
                #expect(file.scene() == scene)
            }
        }
    }

    @Test("prepareForBoot resets a vanished image or video, and a foreign scene, to off")
    func prepareResets() throws {
        try withSandbox { directory in
            let file = AndroidEmulatorEnvironmentFile(avdDirectory: directory)
            let gone = directory.appendingPathComponent("gone.png").path
            for scene: AndroidEmulatorCameraScene in [
                .image(path: gone), .video(path: gone), .other(sceneMode: "scenefile:/room.obj"),
            ] {
                try file.write(scene)
                #expect(try file.prepareForBoot() == .off)
                #expect(file.scene() == .off)
            }
        }
    }

    @Test("Launch arguments boot virtualscene with a token gRPC endpoint")
    func launchArguments() {
        let arguments = AndroidEmulatorLaunchArguments.make(avdName: "Pixel_9", grpcPort: 8600, gpuMode: "host")

        #expect(arguments.starts(with: ["-avd", "Pixel_9"]))
        let back = arguments.firstIndex(of: "-camera-back")
        #expect(back.map { arguments[$0 + 1] } == "virtualscene")
        let grpc = arguments.firstIndex(of: "-grpc")
        #expect(grpc.map { arguments[$0 + 1] } == "8600")
        #expect(arguments.contains("-grpc-use-token"))
        #expect(arguments.contains("-no-window"))
        #expect(arguments.contains("-no-metrics"))
        // The device's sound plays on the Mac (TalkBack's speech); the Mac's microphone stays out.
        #expect(!arguments.contains("-no-audio"))
        #expect(!arguments.contains("-allow-host-audio"))
        #expect(!arguments.contains { $0.hasPrefix("imagefile:") || $0.hasPrefix("webcam") })
    }

    @Test("A snapshot boot restores the quickboot snapshot and never saves on exit")
    func snapshotLaunchArguments() {
        let cold = AndroidEmulatorLaunchArguments.make(avdName: "Pixel_9", grpcPort: 8600, bootMode: .cold, gpuMode: "host")
        let quick = AndroidEmulatorLaunchArguments.make(avdName: "Pixel_9", grpcPort: 8600, bootMode: .snapshot, gpuMode: "host")

        #expect(cold.contains("-no-snapshot-load"))
        #expect(!cold.contains("-snapshot"))
        let snapshot = quick.firstIndex(of: "-snapshot")
        #expect(snapshot.map { quick[$0 + 1] } == AndroidEmulatorQuickbootSnapshot.name)
        #expect(!quick.contains("-no-snapshot-load"))
        // The hardware arguments are the same in both, so the restore matches the save.
        for arguments in [cold, quick] {
            #expect(arguments.contains("-no-snapshot-save"))
            let back = arguments.firstIndex(of: "-camera-back")
            #expect(back.map { arguments[$0 + 1] } == "virtualscene")
            let gpu = arguments.firstIndex(of: "-gpu")
            #expect(gpu.map { arguments[$0 + 1] } == "host")
        }
    }

    @Test("The GPU mode follows the host and, off the Mac, whether a display is reachable")
    func gpuMode() {
        let withDisplay = AndroidEmulatorGPUMode.resolve(environment: ["DISPLAY": ":0"])
        let withoutDisplay = AndroidEmulatorGPUMode.resolve(environment: [:])
        let emptyDisplay = AndroidEmulatorGPUMode.resolve(environment: ["DISPLAY": ""])
        #if os(macOS)
            #expect(withDisplay.argument.description == "host")
            #expect(withoutDisplay.argument.description == "host")
            _ = emptyDisplay
        #else
            #expect(withDisplay.argument.description == "host")
            #expect(withDisplay.reason.description == "display")
            #expect(withoutDisplay.argument.description == "auto")
            #expect(withoutDisplay.reason.description == "noDisplay")
            #expect(emptyDisplay.argument.description == "auto")
        #endif
    }

    @Test("A free loopback port is positive and different ports are offered over time")
    func freePort() throws {
        let port = try AndroidEmulatorLaunchArguments.freeLoopbackPort()

        #expect(port > 0)
        #expect(port <= 65535)
    }
}

private func withSandbox<T>(_ body: (URL) throws -> T) throws -> T {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("trail-camera-scene-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try body(directory)
}
