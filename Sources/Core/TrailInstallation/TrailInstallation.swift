import Foundation
import TrailLogging

/// Which `traild` build a process is, so a client only ever talks to the daemon from its own build.
///
/// The app, the CLI and the MCP server each start the `traild` next to their own executable. A
/// daemon left running by another build — an older install, a rebuild at the same path, another
/// worktree — would otherwise be reused as long as its major protocol matched, and the client
/// would quietly lose whatever that daemon does not have.
public enum TrailBuildIdentity {
    /// The identity of the build whose executable is at `url`: the executable's own identity plus
    /// that of the `TrailKit` library it loads from next to it, joined as `<executable>|<library>`.
    /// All of Trail's code lives in the library, so the executable alone barely changes between
    /// builds. Where no library is found (a static or test build) the identity is the executable's
    /// alone. `nil` when the executable cannot be read.
    public static func of(executableAt url: URL) -> String? {
        of(executableAt: url, library: TrailKitLibrary.beside(executable: url))
    }

    /// The identity of the executable at `url` joined with that of the library at `library`
    /// (`nil`: executable alone, also when the library cannot be read).
    static func of(executableAt url: URL, library: URL?) -> String? {
        guard let executable = fileIdentity(at: url) else { return nil }
        guard let library, let loaded = fileIdentity(at: library) else { return executable }
        return "\(executable)|\(loaded)"
    }

    /// The identity of one file: its Mach-O UUID (it changes with every link), or its size and
    /// modification time where there is no UUID to read. `nil` when it cannot be read.
    static func fileIdentity(at url: URL) -> String? {
        let path = url.resolvingSymlinksInPath().path
        if let uuid = machOUUID(atPath: path) {
            return "uuid:\(uuid)"
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date
        else {
            return nil
        }
        return "file:\(size.int64Value)-\(Int64(modified.timeIntervalSince1970 * 1_000))"
    }

    /// The running process's own identity: its executable plus the `TrailKit` image dyld actually
    /// loaded (the one this code lives in), so a daemon registers what it runs.
    public static var current: String? {
        guard let executable = TrailExecutable.current else { return nil }
        let image = TrailKitLibrary.loadedImage()
        let library = image.flatMap { $0.resolvingSymlinksInPath() == executable ? nil : $0 }
        return of(executableAt: executable, library: library)
    }

    /// `LC_UUID` of a thin or universal 64-bit Mach-O. Universal binaries carry one UUID per slice;
    /// the first slice stands for the file, which is enough to tell two builds apart.
    static func machOUUID(atPath path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 64 * 1_024), header.count >= 32 else {
            return nil
        }
        let magic = header.readUInt32(at: 0, bigEndian: false)
        switch magic {
        case 0xFEED_FACF: // MH_MAGIC_64
            return uuid(inThinHeader: header, at: 0)
        case 0xBEBA_FECA: // FAT_MAGIC read little-endian (the fat header is big-endian)
            let count = header.readUInt32(at: 4, bigEndian: true)
            guard count > 0, header.count >= 8 + 20 else { return nil }
            let offset = Int(header.readUInt32(at: 8 + 8, bigEndian: true))
            guard (try? handle.seek(toOffset: UInt64(offset))) != nil,
                  let slice = try? handle.read(upToCount: 64 * 1_024)
            else {
                return nil
            }
            return uuid(inThinHeader: slice, at: 0)
        default:
            return nil
        }
    }

    private static func uuid(inThinHeader data: Data, at base: Int) -> String? {
        guard data.readUInt32(at: base, bigEndian: false) == 0xFEED_FACF else { return nil }
        let commandCount = Int(data.readUInt32(at: base + 16, bigEndian: false))
        var cursor = base + 32 // mach_header_64
        for _ in 0 ..< commandCount {
            guard cursor + 8 <= data.count else { return nil }
            let command = data.readUInt32(at: cursor, bigEndian: false)
            let size = Int(data.readUInt32(at: cursor + 4, bigEndian: false))
            guard size >= 8 else { return nil }
            if command == 0x1B { // LC_UUID
                guard cursor + 24 <= data.count else { return nil }
                return data[(data.startIndex + cursor + 8) ..< (data.startIndex + cursor + 24)]
                    .map { String(format: "%02x", $0) }
                    .joined()
            }
            cursor += size
        }
        return nil
    }
}

public enum TrailExecutable {
    /// The executable path as invoked, which can be a link.
    public static var invoked: URL? { Bundle.main.executableURL }
    /// The installed executable, after resolving any links.
    public static var current: URL? { invoked?.resolvingSymlinksInPath() }
}

/// Where the shared `TrailKit` library sits relative to a Trail executable.
public enum TrailKitLibrary {
    /// Candidate paths, in the same order as the executables' rpaths: the SwiftPM build folder
    /// (`@loader_path`, the library right beside `traild` in `.build/debug`), the app bundle's
    /// `Contents/Frameworks`, then the CLI-only layout's `lib`. Missing one dyld finds makes the
    /// client expect another identity than the daemon registers, and replace it in a loop.
    static func candidates(beside executable: URL) -> [URL] {
        let directory = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        return [
            directory.appendingPathComponent("libTrailKit.dylib"),
            directory.appendingPathComponent("../Frameworks/TrailKit.framework/Versions/A/TrailKit"),
            directory.appendingPathComponent("../Frameworks/TrailKit.framework/TrailKit"),
            directory.appendingPathComponent("../lib/libTrailKit.dylib"),
        ].map(\.standardizedFileURL)
    }

    /// The library an executable at `executable` loads, `nil` when there is none (static build).
    public static func beside(executable: URL) -> URL? {
        candidates(beside: executable).first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The image dyld loaded this code from (`TrailKit`, or the executable itself when linked
    /// statically).
    static func loadedImage() -> URL? {
        #if canImport(Darwin)
            let marker: @convention(c) () -> Void = {}
            var info = Dl_info()
            guard dladdr(unsafeBitCast(marker, to: UnsafeRawPointer.self), &info) != 0,
                  let name = info.dli_fname
            else { return nil }
            return URL(fileURLWithPath: String(cString: name)).resolvingSymlinksInPath()
        #else
            // Off the Mac `TrailKit` links statically (Package.swift), so this code lives in the
            // executable itself.
            return Bundle.main.executableURL?.resolvingSymlinksInPath()
        #endif
    }
}

/// Where a Trail executable finds its resource bundles.
///
/// - App: `Trail.app/Contents/MacOS/<exe>` keeps them in `Contents/Resources`.
/// - CLI only: `<prefix>/bin/<exe>` keeps them in `bin/` beside the executable, and the library
///   in `<prefix>/lib` (see `TrailKitLibrary`).
/// - Anything else (a build folder, a `libexec`): the executable's own folder.
public enum TrailInstallationLayout {
    public static func resourcesDirectory(for executable: URL?) -> URL? {
        guard let executable else { return nil }
        let directory = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = directory.deletingLastPathComponent()
        guard directory.lastPathComponent == "MacOS",
              contents.lastPathComponent == "Contents",
              contents.deletingLastPathComponent().pathExtension.lowercased() == "app"
        else { return directory } // also the `bin/` layout: resources sit next to the executable
        return contents.appendingPathComponent("Resources", isDirectory: true)
    }
}

/// The `traild` a client starts: the one next to the client's own executable (inside the app
/// bundle, or beside the CLI in a build folder), unless the client was told another.
public enum TrailDaemonExecutable {
    public static func resolve(configured: URL?, clientExecutable: URL? = TrailExecutable.current) -> URL? {
        if let configured { return configured.standardizedFileURL }
        return clientExecutable?
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .appendingPathComponent(TrailProduct.daemonName, isDirectory: false)
            .standardizedFileURL
    }
}

/// The `trail` command of this installation: the one next to the running executable (the CLI itself,
/// or `Contents/MacOS/<command>` beside the app binary), links resolved. `nil` when it is not on disk,
/// so a process that ships no CLI never points the command link at itself.
public enum TrailCommandExecutable {
    public static func resolve(
        clientExecutable: URL? = TrailExecutable.current,
        fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        guard let command = clientExecutable?
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .appendingPathComponent(TrailProduct.commandName, isDirectory: false)
            .standardizedFileURL,
            fileExists(command.path)
        else { return nil }
        return command
    }
}

/// Where Trail keeps its data when `TRAIL_HOME` does not say.
///
/// A release build shares one folder (`Trail`), so the app, its CLI and its MCP server meet the
/// same daemon. A development build gets a folder of its own, keyed by the `traild` it runs: builds
/// from different worktrees run side by side, each with its own daemon, instead of replacing each
/// other's.
public enum TrailDataHome {
    /// Whether this process was compiled for development (a Debug build).
    public static var isDevelopmentBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// `daemonExecutable` is the `traild` this process runs or would start; a development build
    /// keys its folder by it. The override always wins.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = TrailUserHome.directory,
        daemonExecutable: URL?,
        development: Bool = isDevelopmentBuild
    ) -> URL {
        if let override = environment[TrailProduct.homeEnvironmentKey], !override.isEmpty {
            let home = URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
            logger.debug("Data folder resolved", ["source": .public(TrailProduct.homeEnvironmentKeyLiteral), "home": .private(home.path)])
            return home
        }
        let base = releaseHome(environment: environment, homeDirectory: homeDirectory)
        guard development, let daemonExecutable else {
            logger.debug("Data folder resolved", ["source": .public("release"), "home": .private(base.path)])
            return base
        }
        let home = base
            .deletingLastPathComponent()
            .appendingPathComponent(base.lastPathComponent + "-dev", isDirectory: true)
            .appendingPathComponent(developmentKey(for: daemonExecutable), isDirectory: true)
            .standardizedFileURL
        // Which traild keyed the folder is the first thing to check when two builds do not meet.
        logger.debug("Data folder resolved", [
            "source": .public("development"),
            "home": .private(home.path),
            "traild": .private(daemonExecutable.path),
        ])
        return home
    }

    private static let logger = TrailLogger(.install, "data-home")

    /// A short, stable name for the folder of the build whose `traild` lives at `executable`.
    public static func developmentKey(for executable: URL) -> String {
        let directory = executable.resolvingSymlinksInPath().standardizedFileURL
            .deletingLastPathComponent().path
        // FNV-1a, 64-bit: stable across runs and platforms, unlike `Hasher`.
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in directory.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return String(hash, radix: 16).leftPadded(to: 16)
    }

    static func releaseHome(environment: [String: String], homeDirectory: URL) -> URL {
        #if os(macOS)
        homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent(TrailProduct.dataFolderName, isDirectory: true)
        #else
        if let localAppData = environment["LOCALAPPDATA"], !localAppData.isEmpty {
            URL(fileURLWithPath: localAppData, isDirectory: true)
                .appendingPathComponent(TrailProduct.dataFolderName, isDirectory: true)
        } else if let xdg = environment["XDG_DATA_HOME"], !xdg.isEmpty {
            URL(fileURLWithPath: xdg, isDirectory: true)
                .appendingPathComponent(TrailProduct.xdgFolderName, isDirectory: true)
        } else {
            homeDirectory
                .appendingPathComponent(".local", isDirectory: true)
                .appendingPathComponent("share", isDirectory: true)
                .appendingPathComponent(TrailProduct.xdgFolderName, isDirectory: true)
        }
        #endif
    }
}

/// Where every Trail on this Mac records which devices it drives, whatever its data folder.
///
/// Release, development builds and test daemons with their own `TRAIL_HOME` all see the same
/// Simulators, so they meet in one folder outside any data folder. `TRAIL_DEVICE_OWNERS_DIR`
/// overrides it (tests).
public enum TrailDeviceOwnersDirectory {
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = TrailUserHome.directory
    ) -> URL {
        if let override = environment["TRAIL_DEVICE_OWNERS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
        }
        let release = TrailDataHome.releaseHome(environment: environment, homeDirectory: homeDirectory)
        return release
            .deletingLastPathComponent()
            .appendingPathComponent(release.lastPathComponent + "-devices", isDirectory: true)
            .standardizedFileURL
    }
}

/// The list of iPhones every Trail on this Mac shares: `<Application Support>/Trail-shared/ios-devices.json`.
///
/// Release, development builds and every worktree's build read and write the same file, so an iPhone
/// one Trail has seen is a candidate for all of them (a fresh data folder still finds it over Wi-Fi).
/// It holds UDIDs and when they were last seen, nothing secret. A process with `TRAIL_HOME` set is an
/// isolated test daemon: it neither reads nor writes the shared list, so the path is `nil`.
public enum TrailSharedIOSDeviceListFile {
    public static let fileName = "ios-devices.json"

    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = TrailUserHome.directory
    ) -> URL? {
        if let override = environment[TrailProduct.homeEnvironmentKey], !override.isEmpty {
            return nil
        }
        let release = TrailDataHome.releaseHome(environment: environment, homeDirectory: homeDirectory)
        return release
            .deletingLastPathComponent()
            .appendingPathComponent(release.lastPathComponent + "-shared", isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
            .standardizedFileURL
    }
}

/// Where every Trail on this Mac records who started the adb server on port 5037 (one server per Mac,
/// so one record every Trail reads). `TRAIL_ADB_SERVER_RECORD` overrides it (tests).
public enum TrailADBServerRecordFile {
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = TrailUserHome.directory
    ) -> URL {
        if let override = environment["TRAIL_ADB_SERVER_RECORD"], !override.isEmpty {
            return URL(fileURLWithPath: override).standardizedFileURL
        }
        let release = TrailDataHome.releaseHome(environment: environment, homeDirectory: homeDirectory)
        return release
            .deletingLastPathComponent()
            .appendingPathComponent(release.lastPathComponent + "-adb-server.json")
            .standardizedFileURL
    }
}

private extension Data {
    func readUInt32(at offset: Int, bigEndian: Bool) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        var value: UInt32 = 0
        for index in 0 ..< 4 {
            let byte = UInt32(self[startIndex + offset + index])
            value |= bigEndian ? byte << (8 * (3 - index)) : byte << (8 * index)
        }
        return value
    }
}

private extension String {
    func leftPadded(to length: Int) -> String {
        count >= length ? self : String(repeating: "0", count: length - count) + self
    }
}

/// The signed-in user's home folder, where the Mac keeps Trail's data. iPhone and iPad have no
/// such folder: there the app's own home stands in, and nothing in it is a Trail data folder.
public enum TrailUserHome {
    public static var directory: URL {
        #if os(iOS)
        URL.homeDirectory
        #else
        FileManager.default.homeDirectoryForCurrentUser
        #endif
    }
}
