import Foundation

/// One Mac camera as the Emulator's gRPC `getHostCameras` reports it.
public struct AndroidEmulatorHostCamera: Sendable, Hashable {
    /// The AVFoundation unique ID: stable across boots and plugs, and the argument the
    /// environment scene takes (`webcam:<id>`).
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// The calls Trail makes on a running Emulator's gRPC endpoint.
public protocol AndroidEmulatorControlling: Sendable {
    /// `environment.ini` as the Emulator renders it now.
    func environment() async throws -> [String: String]
    /// Replaces `environment.ini` and reloads the scene, live, even while a camera is open.
    func setEnvironment(_ environment: [String: String]) async throws
    func hostCameras() async throws -> [AndroidEmulatorHostCamera]
    /// The GPS fix the device reports now (latitude, longitude in degrees).
    func gpsFix() async throws -> (latitude: Double, longitude: Double)
    /// Sets the GPS fix the device reports (asynchronous on the Emulator: the guest samples at 1 Hz).
    func setGpsFix(latitude: Double, longitude: Double) async throws
    /// Touches (`touching`) or lifts the finger of the registered fingerprint `fingerID`.
    func sendFingerprint(fingerID: Int, touching: Bool) async throws
    /// Overrides one sensor (`acceleration`: x, y, z in m/s²); asynchronous on the Emulator.
    func setSensor(_ sensor: AndroidEmulatorSensor, values: [Float]) async throws
    /// The sensor's current value, read on the host.
    func sensorValues(_ sensor: AndroidEmulatorSensor) async throws -> [Float]
    /// Version, uptime, boot completion and heartbeat of the Emulator.
    func status() async throws -> AndroidEmulatorStatus
    /// The guest's logcat as it is written, one entry per line. The stream ends when the consumer
    /// stops iterating or the endpoint goes away.
    func logcat() -> AsyncThrowingStream<AndroidEmulatorLogcatEntry, any Error>
    /// The guest's sound in real time (48 kHz stereo signed 16-bit PCM at the device volume). The stream ends when
    /// the consumer stops iterating or the endpoint goes away.
    func audioPackets() -> AsyncThrowingStream<AndroidEmulatorAudioPacket, any Error>
}

/// A sensor the Emulator lets Trail read and override (`SensorValue.SensorType`).
public enum AndroidEmulatorSensor: Sendable, Hashable {
    case acceleration
    case gyroscope
    case magneticField
    case orientation
    case temperature
    case proximity
    case light
    case pressure
    case humidity
    case heartRate
}

/// What `getStatus` reports about a running Emulator.
public struct AndroidEmulatorStatus: Sendable, Hashable {
    public let version: String
    /// Milliseconds the Emulator has been running.
    public let uptimeMilliseconds: UInt64
    public let booted: Bool
    /// Increments about once a second while the guest runs.
    public let heartbeat: UInt64

    public init(version: String, uptimeMilliseconds: UInt64, booted: Bool, heartbeat: UInt64) {
        self.version = version
        self.uptimeMilliseconds = uptimeMilliseconds
        self.booted = booted
        self.heartbeat = heartbeat
    }
}

/// One block of the guest's sound: 48 kHz stereo signed 16-bit little-endian PCM. `timestampMicroseconds` is the
/// Emulator's own clock (continuous across packets), unrelated to the host's.
public struct AndroidEmulatorAudioPacket: Sendable, Hashable {
    public let pcm: Data
    public let timestampMicroseconds: UInt64

    public init(pcm: Data, timestampMicroseconds: UInt64) {
        self.pcm = pcm
        self.timestampMicroseconds = timestampMicroseconds
    }
}

/// One logcat line of the guest, parsed from its `threadtime` form
/// (`MM-DD HH:MM:SS.mmm  PID  TID L TAG: message`). A line that does not parse (a buffer banner)
/// keeps its text as `message` with an unknown level.
public struct AndroidEmulatorLogcatEntry: Sendable, Hashable {
    public enum Level: Sendable, Hashable {
        case unknown, verbose, debug, info, warning, error, fatal, silent
    }

    /// Guest wall-clock time as logcat prints it, `MM-DD HH:MM:SS.mmm` (no year, guest time zone).
    public let timestamp: String?
    public let processID: UInt32?
    public let threadID: UInt32?
    public let level: Level
    public let tag: String
    public let message: String

    public init(
        timestamp: String?,
        processID: UInt32?,
        threadID: UInt32?,
        level: Level,
        tag: String,
        message: String
    ) {
        self.timestamp = timestamp
        self.processID = processID
        self.threadID = threadID
        self.level = level
        self.tag = tag
        self.message = message
    }

    /// Parses one `threadtime` line; never fails.
    public init(threadtimeLine line: String) {
        let fields = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
        guard fields.count == 6,
              fields[0].count == 5, fields[0].contains("-"),
              fields[1].count == 12, fields[1].contains(":"),
              let pid = UInt32(fields[2]), let tid = UInt32(fields[3]),
              fields[4].count == 1,
              let separator = fields[5].range(of: ": ") ?? fields[5].range(of: ":")
        else {
            self.init(timestamp: nil, processID: nil, threadID: nil, level: .unknown, tag: "", message: line)
            return
        }
        let level: Level = switch fields[4] {
        case "V": .verbose
        case "D": .debug
        case "I": .info
        case "W": .warning
        case "E": .error
        case "F": .fatal
        case "S": .silent
        default: .unknown
        }
        self.init(
            timestamp: "\(fields[0]) \(fields[1])",
            processID: pid,
            threadID: tid,
            level: level,
            tag: fields[5][..<separator.lowerBound].trimmingCharacters(in: .whitespaces),
            message: String(fields[5][separator.upperBound...])
        )
    }
}

/// Pixel layout of a frame the Emulator composites on the host.
public enum AndroidEmulatorScreenPixelFormat: Sendable, Hashable {
    /// 3 bytes per pixel.
    case rgb888
    /// 4 bytes per pixel.
    case rgba8888
    /// An encoded PNG; CPU-heavy on the Emulator side, meant for single shots.
    case png

    public var bytesPerPixel: Int? {
        switch self {
        case .rgb888: 3
        case .rgba8888: 4
        case .png: nil
        }
    }
}

/// The coarse device orientation the Emulator rotated a frame by.
public enum AndroidEmulatorScreenRotation: Sendable, Hashable {
    case portrait
    case landscape
    case reversePortrait
    case reverseLandscape
}

/// One frame of a display as the Emulator composited it on the host. Unlike any capture inside
/// the guest (screencap, MediaProjection), it includes FLAG_SECURE windows.
public struct AndroidEmulatorScreenFrame: Sendable {
    public let format: AndroidEmulatorScreenPixelFormat
    /// 0×0 while the display is inactive.
    public let width: Int
    public let height: Int
    /// Raw formats are tightly packed, rows top-down: Emulator 37.2 sends them top-down although
    /// the proto comment says bottom-up (checked against a saved frame).
    public let pixels: Data
    /// Monotonic within a stream; gaps are frames the Emulator dropped.
    public let sequence: UInt32
    /// Unix time in microseconds when the Emulator estimates the guest produced the frame.
    public let producedAtMicroseconds: UInt64
    public let rotation: AndroidEmulatorScreenRotation
    /// When this process finished receiving the frame.
    public let receivedAt: Date

    public init(
        format: AndroidEmulatorScreenPixelFormat,
        width: Int,
        height: Int,
        pixels: Data,
        sequence: UInt32,
        producedAtMicroseconds: UInt64,
        rotation: AndroidEmulatorScreenRotation,
        receivedAt: Date
    ) {
        self.format = format
        self.width = width
        self.height = height
        self.pixels = pixels
        self.sequence = sequence
        self.producedAtMicroseconds = producedAtMicroseconds
        self.rotation = rotation
        self.receivedAt = receivedAt
    }

    public var isEmpty: Bool { width == 0 || height == 0 || pixels.isEmpty }
}

/// The host-side screen of a running Emulator, read over its gRPC endpoint.
public protocol AndroidEmulatorScreenCapturing: Sendable {
    /// One frame scaled to fit `maximumWidth`×`maximumHeight` (aspect kept; 0 means the display's
    /// own size; never larger than the display).
    func screenshot(
        format: AndroidEmulatorScreenPixelFormat,
        maximumWidth: Int,
        maximumHeight: Int,
        display: Int
    ) async throws -> AndroidEmulatorScreenFrame

    /// Frames as the guest posts them; the Emulator does not resend an unchanged screen. The
    /// stream ends when the consumer stops iterating or the endpoint goes away.
    ///
    /// `sharedMemoryHandle` (`file:///…`, owned by the caller) asks the Emulator to write each frame
    /// into that mapping instead of the message: frames then arrive with empty `pixels` and the
    /// caller reads the mapping. MMAP won the measurement against in-message frames.
    func screenFrames(
        format: AndroidEmulatorScreenPixelFormat,
        maximumWidth: Int,
        maximumHeight: Int,
        display: Int,
        sharedMemoryHandle: String?,
        bufferingPolicy: AsyncThrowingStream<AndroidEmulatorScreenFrame, any Error>.Continuation
            .BufferingPolicy
    ) -> AsyncThrowingStream<AndroidEmulatorScreenFrame, any Error>
}

/// One finger in an Emulator touch event: a position on the display in its pixels, held while
/// `pressure` is non-zero. `identifier` tracks the finger across events.
public struct AndroidEmulatorTouch: Sendable, Hashable {
    public let x: Int
    public let y: Int
    public let identifier: Int
    public let pressure: Int

    public init(x: Int, y: Int, identifier: Int = 0, pressure: Int) {
        self.x = x
        self.y = y
        self.identifier = identifier
        self.pressure = pressure
    }
}

/// A key the Emulator injects as the device's keyboard would.
public enum AndroidEmulatorKey: Sendable, Hashable {
    /// A w3c `KeyboardEvent.key` value pressed and released: "Enter", "Backspace", "Tab",
    /// "Escape", " ", "ArrowUp"…, and Android's "GoHome", "GoBack", "AppSwitch".
    case press(String)
    /// The key's down edge alone: a held hardware button stays down until its `up`.
    case down(String)
    /// The key's up edge.
    case up(String)
    /// Characters typed one key press each; printable ASCII translates reliably.
    case text(String)
}

/// Touch and key input injected by the Emulator itself, below the guest: it reaches the lock
/// screen and the boot, where no Trail process runs in the guest.
public protocol AndroidEmulatorInputting: Sendable {
    /// The space `sendTouch`'s coordinates are in; nil when the Emulator's configuration could not be read.
    var touchPanel: AndroidEmulatorTouchPanel? { get }
    /// False when the Emulator runs without a hardware keyboard (`AndroidEmulatorHardwareKeyboard`).
    var hasHardwareKeyboard: Bool { get }
    func sendTouch(_ touches: [AndroidEmulatorTouch], display: Int) async throws
    func sendKey(_ key: AndroidEmulatorKey) async throws
}

public extension AndroidEmulatorInputting {
    var hasHardwareKeyboard: Bool { true }
}

/// The coordinate space of the Emulator's `sendTouch`: its configured panel (`hw.lcd.width` x
/// `hw.lcd.height`, natural orientation), which the guest's touchscreen then stretches over the
/// panel that is lit. The two differ on a folded foldable: the cover is lit, `hw.lcd` is the inner
/// panel. Measured on Emulator 37.2 with a Pixel 10 Pro Fold folded: a touch sent in the cover's
/// own pixels (1080 x 2364) landed at x * 1080 / 2076 and y * 2364 / 2152 (`hw.lcd` 2076 x 2152).
public struct AndroidEmulatorTouchPanel: Sendable, Hashable {
    public let width: Int
    public let height: Int

    public init?(width: Int, height: Int) {
        guard width > 0, height > 0 else { return nil }
        self.width = width
        self.height = height
    }

    /// The running Emulator's panel: `hardware-qemu.ini`, which the Emulator writes into the AVD
    /// folder at launch with the configuration it runs (a command-line override included), else the
    /// AVD's `config.ini`. nil when neither has the panel.
    public static func read(avdDirectory: URL) -> AndroidEmulatorTouchPanel? {
        for name in ["hardware-qemu.ini", "config.ini"] {
            let url = avdDirectory.appendingPathComponent(name, isDirectory: false)
            guard let data = FileManager.default.contents(atPath: url.path),
                  let text = String(data: data, encoding: .utf8),
                  let panel = parse(ini: text)
            else { continue }
            return panel
        }
        return nil
    }

    /// `hw.lcd.width` and `hw.lcd.height` of an Emulator ini (`key = value` or `key=value`).
    public static func parse(ini text: String) -> AndroidEmulatorTouchPanel? {
        var values: [String: Int] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            guard key == "hw.lcd.width" || key == "hw.lcd.height" else { continue }
            values[key] = Int(parts[1].trimmingCharacters(in: .whitespaces))
        }
        guard let width = values["hw.lcd.width"], let height = values["hw.lcd.height"] else { return nil }
        return AndroidEmulatorTouchPanel(width: width, height: height)
    }
}

/// Whether an Emulator plays sound at all: `hw.audioOutput` of the configuration it runs. With it off the guest
/// has no audio device, TalkBack is silent on the Mac and `streamAudio` has nothing to send.
public enum AndroidEmulatorAudioOutput {
    /// `hw.audioOutput` of the running Emulator (`AndroidEmulatorHardwareSetting`). nil when neither ini says (the
    /// Emulator's default is on).
    public static func isOn(avdDirectory: URL) -> Bool? {
        AndroidEmulatorHardwareSetting.flag("hw.audioOutput", avdDirectory: avdDirectory)
    }

    /// `hw.audioOutput` of an Emulator ini.
    public static func parse(ini text: String) -> Bool? {
        AndroidEmulatorHardwareSetting.flag("hw.audioOutput", ini: text)
    }
}

/// Whether an Emulator has a hardware keyboard: `hw.keyboard` of the configuration it runs. TalkBack takes its
/// keyboard commands from a hardware keyboard only; without one it ignores them, moving nothing and saying nothing
/// (measured, API 36).
public enum AndroidEmulatorHardwareKeyboard {
    /// `hw.keyboard` of the running Emulator (`AndroidEmulatorHardwareSetting`). nil when neither ini says.
    public static func isOn(avdDirectory: URL) -> Bool? {
        AndroidEmulatorHardwareSetting.flag("hw.keyboard", avdDirectory: avdDirectory)
    }
}

/// A yes/no setting of the configuration an Emulator runs.
public enum AndroidEmulatorHardwareSetting {
    /// `key` in `hardware-qemu.ini`, which the Emulator writes into the AVD folder at launch with the configuration
    /// it runs (a command-line override included), else in the AVD's `config.ini`. nil when neither says.
    public static func flag(_ key: String, avdDirectory: URL) -> Bool? {
        for name in ["hardware-qemu.ini", "config.ini"] {
            let url = avdDirectory.appendingPathComponent(name, isDirectory: false)
            guard let data = FileManager.default.contents(atPath: url.path),
                  let text = String(data: data, encoding: .utf8),
                  let value = flag(key, ini: text)
            else { continue }
            return value
        }
        return nil
    }

    /// `key` of an Emulator ini (`key = value` or `key=value`; `yes`/`no`, `true`/`false`).
    public static func flag(_ key: String, ini text: String) -> Bool? {
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == key else { continue }
            switch parts[1].trimmingCharacters(in: .whitespaces).lowercased() {
            case "yes", "true": return true
            case "no", "false": return false
            default: return nil
            }
        }
        return nil
    }
}

/// Where a running Emulator listens for gRPC, read from the discovery file the Emulator writes
/// for itself (`pid_<pid>.ini`): it carries the port, the token minted for this process (with
/// `-grpc-use-token`), the AVD directory and the command line it was started with.
public struct AndroidEmulatorControlEndpoint: Sendable, Hashable {
    public let processID: Int32
    public let avdName: String
    public let port: Int
    /// Present only when the Emulator was started with `-grpc-use-token`. Without it the
    /// endpoint expects a signed JWT (Android Studio's default), which Trail does not mint.
    public let token: String?
    public let avdDirectory: URL?
    public let arguments: [String]
    /// The console port (`port.serial`); ADB names this Emulator `emulator-<consolePort>`.
    public let consolePort: Int?

    public init(
        processID: Int32,
        avdName: String,
        port: Int,
        token: String?,
        avdDirectory: URL?,
        arguments: [String],
        consolePort: Int? = nil
    ) {
        self.processID = processID
        self.avdName = avdName
        self.port = port
        self.token = token
        self.avdDirectory = avdDirectory
        self.arguments = arguments
        self.consolePort = consolePort
    }

    /// The value of `-camera-back`, if the command line has one.
    public var cameraBack: String? {
        guard let index = arguments.firstIndex(of: "-camera-back"),
              arguments.indices.contains(index + 1)
        else { return nil }
        return arguments[index + 1]
    }
}

public enum AndroidEmulatorControlEndpointLocator {
    /// The directory the Emulator writes its discovery files to on this host.
    public static func discoveryDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        #if os(macOS)
            return homeDirectory
                .appendingPathComponent("Library/Caches/TemporaryItems/avd/running", isDirectory: true)
        #else
            if let runtime = environment["XDG_RUNTIME_DIR"], !runtime.isEmpty {
                return URL(fileURLWithPath: runtime, isDirectory: true)
                    .appendingPathComponent("avd/running", isDirectory: true)
            }
            let user = environment["USER"] ?? "unknown"
            return URL(fileURLWithPath: "/tmp/android-\(user)/avd/running", isDirectory: true)
        #endif
    }

    /// The endpoint of the live Emulator running `avdName`, or nil when none is running. A file
    /// left behind by a crashed Emulator names a dead process and is skipped.
    public static func endpoint(
        avdName: String,
        in directory: URL = discoveryDirectory(),
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 }
    ) -> AndroidEmulatorControlEndpoint? {
        newestLiveEndpoint(in: directory, isAlive: isAlive) { $0.avdName == avdName }
    }

    /// The endpoint of the live Emulator ADB knows as `serial` (`emulator-<console port>`), or nil
    /// for any other serial or when that Emulator wrote no discovery file.
    public static func endpoint(
        serial: String,
        in directory: URL = discoveryDirectory(),
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 }
    ) -> AndroidEmulatorControlEndpoint? {
        guard let consolePort = consolePort(serial: serial) else { return nil }
        return newestLiveEndpoint(in: directory, isAlive: isAlive) { $0.consolePort == consolePort }
    }

    /// `emulator-5554` → 5554; nil for a serial that does not name an Emulator console.
    static func consolePort(serial: String) -> Int? {
        let prefix = "emulator-"
        guard serial.hasPrefix(prefix),
              let port = Int(serial.dropFirst(prefix.count)), port > 0
        else { return nil }
        return port
    }

    private static func newestLiveEndpoint(
        in directory: URL,
        isAlive: (Int32) -> Bool,
        matching matches: (AndroidEmulatorControlEndpoint) -> Bool
    ) -> AndroidEmulatorControlEndpoint? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        let candidates = files
            .filter { $0.lastPathComponent.hasPrefix("pid_") && $0.pathExtension == "ini" }
            .compactMap { url -> (AndroidEmulatorControlEndpoint, Date)? in
                guard let text = try? String(contentsOf: url, encoding: .utf8),
                      let endpoint = parse(discoveryFile: text, fileName: url.lastPathComponent),
                      matches(endpoint),
                      isAlive(endpoint.processID)
                else { return nil }
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return (endpoint, modified)
            }
        return candidates.max { $0.1 < $1.1 }?.0
    }

    static func parse(discoveryFile text: String, fileName: String) -> AndroidEmulatorControlEndpoint? {
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let separator = line.firstIndex(of: "=") else { continue }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            values[key] = value
        }
        let pidText = fileName.dropFirst("pid_".count).dropLast(".ini".count)
        guard let processID = Int32(pidText),
              let avdName = values["avd.id"], !avdName.isEmpty,
              let port = values["grpc.port"].flatMap(Int.init), port > 0
        else { return nil }
        let token = values["grpc.token"].flatMap { $0.isEmpty ? nil : $0 }
        return AndroidEmulatorControlEndpoint(
            processID: processID,
            avdName: avdName,
            port: port,
            token: token,
            avdDirectory: values["avd.dir"].map { URL(fileURLWithPath: $0, isDirectory: true) },
            arguments: values["cmdline"].map(tokenize) ?? [],
            consolePort: values["port.serial"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        )
    }

    /// `cmdline` quotes every argument (`"-avd" "Name" …`).
    static func tokenize(_ line: String) -> [String] {
        var tokens: [String] = []
        var token = ""
        var quoted = false
        var hasToken = false
        for character in line {
            if character == "\"" {
                quoted.toggle()
                hasToken = true
            } else if character.isWhitespace, !quoted {
                if hasToken { tokens.append(token) }
                token = ""
                hasToken = false
            } else {
                token.append(character)
                hasToken = true
            }
        }
        if hasToken { tokens.append(token) }
        return tokens
    }
}
