import Foundation
import TrailAndroidShared
import TrailRuntime

/// How an Emulator boot starts: from the AVD's saved quickboot snapshot, or from a power-on.
public enum AndroidEmulatorBootMode: Sendable, Equatable {
    case cold
    case snapshot
}

public protocol AndroidEmulatorLaunching: Sendable {
    /// Starts the Emulator process for `avdName` and returns how it was asked to boot: `.snapshot`
    /// when the AVD has a quickboot snapshot and `coldBoot` is false, `.cold` otherwise.
    @discardableResult
    func launch(executablePath: String, avdName: String, coldBoot: Bool) async throws -> AndroidEmulatorBootMode
    /// Whether the boot the Emulator started for `avdName` restored the quickboot snapshot. `false`
    /// when the Emulator refused it and powered on instead (the guest is a cold boot then); `nil`
    /// when the launcher cannot tell.
    func restoredSnapshot(avdName: String) async -> Bool?
    /// The host process this launcher started for `avdName` and that still runs, when it knows
    /// one (an Emulator started outside Trail is unknown). Lets a stop wait for the process exit.
    func processIdentifier(avdName: String) async -> Int32?
}

public extension AndroidEmulatorLaunching {
    func restoredSnapshot(avdName _: String) async -> Bool? { nil }
    func processIdentifier(avdName _: String) async -> Int32? { nil }
}

public final class LocalAndroidEmulatorLauncher: AndroidEmulatorLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private var running: [UUID: Process] = [:]
    private var processIdentifiers: [String: Int32] = [:]
    private let avdHome: URL

    public init(avdHome: URL = AndroidAVDHome.directory()) {
        self.avdHome = avdHome
    }

    @discardableResult
    public func launch(
        executablePath: String,
        avdName: String,
        coldBoot: Bool
    ) async throws -> AndroidEmulatorBootMode {
        // The snapshot is the state the last stop left (Trail saves it right before stopping the
        // Emulator), so every boot restores it. After a crash it is the last clean stop: what changed
        // since is lost, nothing older.
        let bootMode: AndroidEmulatorBootMode = !coldBoot
            && AndroidEmulatorQuickbootSnapshot.exists(avdName: avdName, avdHome: avdHome)
            ? .snapshot : .cold
        // The camera scene reloads live only if the AVD loaded `environment.ini` at boot.
        try AndroidEmulatorEnvironmentFile(avdName: avdName, avdHome: avdHome).prepareForBoot()
        let identifier = UUID()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        let gpu = AndroidEmulatorGPUMode.resolve(environment: ProcessInfo.processInfo.environment)
        // Software rendering makes every frame slow enough to miss double taps and typing deadlines.
        AndroidLog.device.notice("Android Emulator GPU mode", [
            "avd": .private(avdName),
            "gpu": .public(gpu.argument),
            "reason": .public(gpu.reason),
        ])
        process.arguments = try AndroidEmulatorLaunchArguments.make(
            avdName: avdName,
            grpcPort: AndroidEmulatorLaunchArguments.freeLoopbackPort(),
            bootMode: bootMode,
            gpuMode: gpu.argument.description
        )
        process.standardInput = FileHandle.nullDevice
        // The Emulator says whether it restored the snapshot on its own output; a file beside the
        // AVD keeps that for `restoredSnapshot` (no log file: the output is dropped).
        let log = AndroidEmulatorQuickbootSnapshot.logURL(avdName: avdName, avdHome: avdHome)
        if let handle = Self.openLog(at: log) {
            process.standardOutput = handle
            process.standardError = handle
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        process.terminationHandler = { [weak self] finished in
            self?.remove(identifier, avdName: avdName, processIdentifier: finished.processIdentifier)
        }

        lock.withLock {
            running[identifier] = process
        }
        SpawnLedger.shared.recordStart(
            executable: executablePath,
            arguments: process.arguments ?? []
        )
        do {
            try process.run()
            lock.withLock {
                processIdentifiers[avdName] = process.processIdentifier
            }
        } catch {
            remove(identifier, avdName: avdName, processIdentifier: nil)
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator process could not be started.",
                retryable: true,
                details: [.init(key: "avd", value: avdName)]
            )
        }
        return bootMode
    }

    public func restoredSnapshot(avdName: String) async -> Bool? {
        let log = AndroidEmulatorQuickbootSnapshot.logURL(avdName: avdName, avdHome: avdHome)
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return nil }
        return AndroidEmulatorQuickbootSnapshot.restored(inEmulatorOutput: text)
    }

    private static func openLog(at url: URL) -> FileHandle? {
        let manager = FileManager.default
        guard manager.createFile(atPath: url.path, contents: nil) else {
            AndroidLog.device.debug(
                "Emulator output log could not be created",
                ["path": .private(url.path)]
            )
            return nil
        }
        return try? FileHandle(forWritingTo: url)
    }

    public func processIdentifier(avdName: String) async -> Int32? {
        lock.withLock { processIdentifiers[avdName] }
    }

    private func remove(_ identifier: UUID, avdName: String, processIdentifier: Int32?) {
        lock.withLock {
            running[identifier] = nil
            if let processIdentifier, processIdentifiers[avdName] == processIdentifier {
                processIdentifiers[avdName] = nil
            }
        }
    }
}

enum AndroidEmulatorLaunchArguments {
    /// `-no-metrics`: emulator 37.x warns that its usage-metrics question "will turn into a
    /// one-time blocking prompt" (measured); a headless boot can never answer it.
    ///
    /// `-gpu host`: with `-no-window` the default `auto` picks a software renderer (lavapipe /
    /// SwiftShader), so every app draws on the host CPU. Measured on API 36, SystemUI
    /// shade: 72% janky frames, median 57 ms → 12% janky, median 17 ms (60 fps) with the host GPU
    /// (gfxstream on Metal); cold boot 28 s → 19 s. The mirror reads the Emulator's own composited
    /// frames over gRPC, which the host renderer produces too.
    /// `-camera-back virtualscene`: the back camera renders the AVD environment scene, which
    /// Trail switches live over gRPC (`AndroidEmulatorCameraScene`); no source needs a reboot.
    ///
    /// Audio stays on: the device's sound plays on the Mac, so TalkBack's speech
    /// is heard (`-no-audio` left only the text). Input stays off: without `-allow-host-audio` the
    /// Emulator zeroes the Mac's microphone.
    ///
    /// `-grpc <port> -grpc-use-token`: the Emulator mints a token and writes it, with the port,
    /// to its own discovery file; Trail reads both from there. Without the flag the endpoint
    /// expects an Android Studio JWT.
    ///
    /// Snapshots: a cold boot passes `-no-snapshot-load`; a boot from the saved snapshot passes
    /// `-snapshot`. Both keep `-no-snapshot-save`: the Emulator never saves on its own exit, Trail
    /// saves `AndroidEmulatorQuickbootSnapshot.name` itself right before it stops the Emulator, so
    /// the snapshot is the state the user left. The restore needs the same
    /// hardware arguments as the save (camera, GPU, audio).
    static func make(
        avdName: String,
        grpcPort: Int,
        bootMode: AndroidEmulatorBootMode = .cold,
        gpuMode: String
    ) -> [String] {
        let snapshot: [String] = switch bootMode {
        case .cold: ["-no-snapshot-load"]
        case .snapshot: ["-snapshot", AndroidEmulatorQuickbootSnapshot.name]
        }
        return ["-avd", avdName]
            + ["-camera-back", AndroidEmulatorCameraScene.cameraBackValue]
            + ["-grpc", String(grpcPort), "-grpc-use-token"]
            + ["-no-window", "-gpu", gpuMode] + snapshot + ["-no-snapshot-save", "-no-metrics"]
    }

    /// A TCP port free on 127.0.0.1 right now (the kernel picks it). Each Emulator gets its own,
    /// so two AVDs never collide on the 8554 default.
    static func freeLoopbackPort() throws -> Int {
        #if canImport(Glibc)
            let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard descriptor >= 0 else { throw portUnavailable() }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw portUnavailable() }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        guard named == 0 else { throw portUnavailable() }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    private static func portUnavailable() -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "No local port is free for the Android Emulator control endpoint.",
            retryable: true,
            details: [.init(key: "operation", value: "grpc-port")]
        )
    }
}

/// The quickboot snapshot Trail keeps per AVD: saved when Trail stops the Emulator, restored by the
/// next boot.
public enum AndroidEmulatorQuickbootSnapshot {
    public static let name = "trail-quickboot"

    static func folder(avdName: String, avdHome: URL) -> URL {
        AndroidAVDInstallation.avdFolder(avdName: avdName, in: avdHome)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    static func exists(avdName: String, avdHome: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: folder(avdName: avdName, avdHome: avdHome)
                .appendingPathComponent("snapshot.pb").path
        )
    }

    /// Drops the snapshot, so the next boot is cold and saves a new one.
    static func discard(avdName: String, avdHome: URL) {
        let url = folder(avdName: avdName, avdHome: avdHome)
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Nothing to drop.
        } catch {
            AndroidLog.device.debug(
                "Quickboot snapshot could not be discarded",
                ["avd": .private(avdName), "error": .error(error)]
            )
        }
    }

    static func logURL(avdName: String, avdHome: URL) -> URL {
        AndroidAVDInstallation.avdFolder(avdName: avdName, in: avdHome)
            .appendingPathComponent("trail-emulator.log", isDirectory: false)
    }

    /// Reads the Emulator's own account of the boot: it prints this line once the snapshot is loaded
    /// (and `Failed to load snapshot` when it refuses it).
    static func restored(inEmulatorOutput text: String) -> Bool {
        text.contains("Successfully loaded snapshot")
    }
}

/// The Emulator's `-gpu` mode for this host.
///
/// On the Mac, `host` always (Apple Silicon renders on the GPU). On Linux the Emulator reaches
/// the host GPU through X11/GLX even with `-no-window`, so `host` needs a display: with no
/// `DISPLAY` it fails to open one, cannot start its renderer and hangs before adb comes up
/// (measured on an Intel HD 4400, emulator 37.3.10). `auto` is no substitute: it picked
/// SwiftShader on that machine with and without a display. On SwiftShader the sample app drew a
/// frame every 1-3 s, so double taps missed Compose's 300 ms window and typing ran out the
/// action deadline; with `host` boot went from 106 s to 40 s and every action answered in 2-3 s.
/// Without a display Trail keeps `auto` (software rendering) and says why in the log.
struct AndroidEmulatorGPUMode {
    /// Static so the log can show them as public values.
    let argument: StaticString
    let reason: StaticString

    static func resolve(environment: [String: String]) -> Self {
        #if os(macOS)
            Self(argument: "host", reason: "mac")
        #else
            if let display = environment["DISPLAY"], !display.isEmpty {
                Self(argument: "host", reason: "display")
            } else {
                Self(argument: "auto", reason: "noDisplay")
            }
        #endif
    }
}
