import Foundation
import TrailRuntime

/// What the Emulator's back camera shows. Trail boots every Android Emulator with
/// `-camera-back virtualscene`: that camera renders the AVD's environment scene, which the
/// Emulator reloads live (gRPC `setEnvironment`), even while an app has the camera open. So the
/// source changes without a reboot, and a Mac webcam is captured only while the guest camera is
/// open (the scene starts AVCaptureSession on the first camera client and stops it on the last).
///
/// The scene is `scene.mode` in `<avd>/environment.ini`: `<mode>:<argument>`.
public enum AndroidEmulatorCameraScene: Sendable, Hashable {
    /// Black frames: the camera is "off" for apps, which still see a camera device.
    case off
    case image(path: String)
    case video(path: String)
    /// A Mac camera by its AVFoundation unique ID.
    case webcam(id: String)
    /// A scene Trail did not set (the Emulator's default 3D room, a 360 image…).
    case other(sceneMode: String)

    public static let cameraBackValue = "virtualscene"
    public static let environmentFileName = "environment.ini"

    public init(sceneMode: String) {
        let parts = sceneMode.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let mode = parts.first.map(String.init) ?? ""
        let argument = parts.count > 1 ? String(parts[1]) : ""
        switch mode {
        case "color" where argument.lowercased() == "#000000":
            self = .off
        case "imagefile" where !argument.isEmpty:
            self = .image(path: argument)
        case "videofile" where !argument.isEmpty:
            self = .video(path: argument)
        case "webcam" where !argument.isEmpty:
            self = .webcam(id: argument)
        default:
            self = .other(sceneMode: sceneMode)
        }
    }

    /// The scene of an environment as `getEnvironment` returns it, or as `environment.ini` holds it.
    public init(environment: [String: String]) {
        self.init(sceneMode: environment["scene.mode"] ?? "")
    }

    public var sceneMode: String {
        switch self {
        case .off: "color:#000000"
        case let .image(path): "imagefile:\(path)"
        case let .video(path): "videofile:\(path)"
        case let .webcam(id): "webcam:\(id)"
        case let .other(sceneMode): sceneMode
        }
    }

    /// The whole environment Trail sets: the Emulator replaces `environment.ini` with it.
    public var environment: [String: String] {
        ["version": "1", "scene.mode": sceneMode]
    }

    /// The file the scene reads, if any.
    public var filePath: String? {
        switch self {
        case let .image(path), let .video(path): path
        case .off, .webcam, .other: nil
        }
    }

    public var environmentFileContents: String {
        environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)\n" }.joined()
    }

    /// Parses `environment.ini` (`key=value` lines).
    public static func environment(fromFileContents text: String) -> [String: String] {
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let separator = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<separator].trimmingCharacters(in: .whitespaces)
            values[key] = trimmed[trimmed.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        }
        return values
    }
}

/// The AVD's `environment.ini`. The Emulator reloads the scene only if it loaded this file at
/// boot ("Cannot reload, AVD didn't load environment.ini"), so it must exist before every boot.
public struct AndroidEmulatorEnvironmentFile: Sendable {
    public let url: URL

    public init(avdDirectory: URL) {
        url = avdDirectory.appendingPathComponent(
            AndroidEmulatorCameraScene.environmentFileName,
            isDirectory: false
        )
    }

    /// The AVD's own folder, as its `<avdName>.ini` declares it; the folder name can differ from the AVD name.
    public init(avdName: String, avdHome: URL = AndroidAVDHome.directory()) {
        self.init(avdDirectory: AndroidAVDDeviceFrameResolver.avdFolder(named: avdName, in: avdHome))
    }

    public func scene(fileManager: FileManager = .default) -> AndroidEmulatorCameraScene? {
        guard fileManager.fileExists(atPath: url.path),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        return AndroidEmulatorCameraScene(
            environment: AndroidEmulatorCameraScene.environment(fromFileContents: text)
        )
    }

    public func write(_ scene: AndroidEmulatorCameraScene) throws {
        do {
            try Data(scene.environmentFileContents.utf8).write(to: url, options: .atomic)
        } catch {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator camera environment could not be written.",
                retryable: true,
                details: [
                    .init(key: "operation", value: "write-environment"),
                    .init(key: "path", value: url.path),
                ]
            )
        }
    }

    /// Makes the file bootable: the scene Trail last set stays, unless it reads a file that is
    /// gone (the Emulator would fall back to its default image) or it is not a Trail scene.
    /// Returns the scene the boot will show.
    @discardableResult
    public func prepareForBoot(fileManager: FileManager = .default) throws -> AndroidEmulatorCameraScene {
        let current = scene(fileManager: fileManager)
        let usable: AndroidEmulatorCameraScene = switch current {
        case .off, .webcam:
            current!
        case let .image(path), let .video(path):
            fileManager.isReadableFile(atPath: path) ? current! : .off
        case .other, .none:
            .off
        }
        if usable != current {
            try write(usable)
        }
        return usable
    }
}

/// Where AVDs live (`ANDROID_AVD_HOME`, `ANDROID_SDK_HOME/.android/avd`, `~/.android/avd`).
public enum AndroidAVDHome {
    public static func directory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        AndroidAVDDeviceFrameResolver.defaultAVDDirectory(environment: environment)
    }
}
