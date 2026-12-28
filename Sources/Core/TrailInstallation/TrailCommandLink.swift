import Foundation
import Synchronization
import TrailLogging

/// The managed link that makes the Trail command available in a terminal (`~/.local/bin/<command>`).
///
/// Only the file system and the values passed in are involved, so a temporary home tests every
/// state. Creating the link is always an explicit action; the only automatic change is
/// re-pointing a link whose target no longer exists (see `repairOncePerProcess`).
public struct TrailCommandLink: Sendable {
    /// Points the link folder somewhere else. A Debug build only works with it, so a development
    /// build never touches the user's real link.
    public static let directoryEnvironmentKey = "TRAIL_COMMAND_LINK_DIR"

    public enum State: Equatable, Sendable {
        case absent
        case pointsHere
        /// A Trail link to another installation; `exists` says whether that installation is still there.
        case pointsToAnotherTrail(target: String, exists: Bool)
        /// A regular file, a folder or a link to another program: Trail never touches it.
        case notTrails(String)
    }

    public enum Error: Swift.Error, Equatable, Sendable, CustomStringConvertible {
        case developmentBuild
        case executableUnknown
        case translocated
        case anotherTrail(target: String)
        case notTrails(String)
        case managedByHomebrew
        case failed(String)

        public var description: String {
            switch self {
            case .developmentBuild:
                "A development build never touches the command link; set \(TrailCommandLink.directoryEnvironmentKey) to use another folder."
            case .executableUnknown:
                "This Trail's executable could not be located."
            case .translocated:
                "Trail is running from a quarantined or disk-image location. Move Trail to Applications first, open it from there, then run this again."
            case .anotherTrail(let target):
                "The command link points to another Trail (\(target)). Use --replace to point it here."
            case .notTrails(let what):
                "The command link location holds something that is not Trail's (\(what)); Trail leaves it alone."
            case .managedByHomebrew:
                "Homebrew links \(TrailProduct.commandName) itself; run `trail cli status` to see it."
            case .failed(let reason):
                "The command link could not be changed: \(reason)"
            }
        }
    }

    public let home: URL
    public let environment: [String: String]
    public let development: Bool
    /// This installation's `trail` command, links resolved; `nil` when it cannot be located.
    public let executable: URL?

    private static let logger = TrailLogger(.install, "command-link")

    public init(
        home: URL = TrailUserHome.directory,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        development: Bool = TrailDataHome.isDevelopmentBuild,
        executable: URL? = TrailCommandExecutable.resolve()
    ) {
        self.home = home
        self.environment = environment
        self.development = development
        self.executable = executable?.resolvingSymlinksInPath()
    }

    /// The link's path, or `nil` for a development build without `TRAIL_COMMAND_LINK_DIR`.
    public var location: URL? {
        if let override = environment[Self.directoryEnvironmentKey], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
                .appendingPathComponent(TrailProduct.commandName, isDirectory: false).standardizedFileURL
        }
        guard !development else { return nil }
        return home
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent(TrailProduct.commandName, isDirectory: false).standardizedFileURL
    }

    /// Whether the link's folder is one of the `PATH` entries.
    public var directoryIsOnPath: Bool {
        guard let directory = location?.deletingLastPathComponent().standardizedFileURL.path else { return false }
        return pathEntries.contains { $0.standardizedFileURL.path == directory }
    }

    /// The line to put in a shell profile (Trail never edits it) so the link's folder is on `PATH` (`$HOME` kept as a
    /// variable when the folder is inside the home); `nil` without a link location.
    public var pathHint: String? {
        guard let folder = location?.deletingLastPathComponent().standardizedFileURL.path else { return nil }
        let homePath = home.standardizedFileURL.path
        let shown = folder == homePath || folder.hasPrefix(homePath + "/")
            ? "$HOME" + folder.dropFirst(homePath.count)
            : folder
        return "export PATH=\"\(shown):$PATH\""
    }

    /// The first executable the Trail command name resolves to on `PATH`.
    public var firstOnPath: URL? {
        pathEntries
            .map { $0.appendingPathComponent(TrailProduct.commandName, isDirectory: false) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Creating or repairing a link can silently shadow the current command. A GUI app may
    /// lack the shell's PATH, and a cask can link straight into Applications from a brew prefix.
    var commandAlreadyProvided: Bool {
        if firstOnPath != nil { return true }
        guard TrailInstallationChannel.appBundle(executable: executable) != nil else { return false }
        // With an isolated link directory, honor only the prefixes supplied by its environment.
        var prefixes = environment[Self.directoryEnvironmentKey]?.isEmpty == false ? [] : ["/opt/homebrew", "/usr/local"]
        if let prefix = environment["HOMEBREW_PREFIX"], prefix.hasPrefix("/") {
            prefixes.append(prefix)
        }
        return prefixes.contains { prefix in
            let command = URL(fileURLWithPath: prefix)
                .appendingPathComponent("bin").appendingPathComponent(TrailProduct.commandName)
            return FileManager.default.isExecutableFile(atPath: command.path)
        }
    }

    private var pathEntries: [URL] {
        (environment["PATH"] ?? "").split(separator: ":").map { URL(fileURLWithPath: String($0), isDirectory: true) }
    }

    /// Where the link points, as the link itself says (standardized, not followed further), whether
    /// or not that file exists; `nil` when there is no link there or it is not a symbolic link.
    public var linkTarget: URL? {
        guard let location else { return nil }
        let destination: String
        do {
            destination = try FileManager.default.destinationOfSymbolicLink(atPath: location.path)
        } catch {
            // No link there, or a file that is not one: both are "no target".
            Self.logger.debug("Command link has no readable target", [
                "path": .private(location.path), "reason": .private(error.localizedDescription),
            ])
            return nil
        }
        return URL(fileURLWithPath: destination, relativeTo: location.deletingLastPathComponent()).standardizedFileURL
    }

    /// Nothing at the path, or a path through something that is not a folder (ENOENT / ENOTDIR).
    private static func isMissing(_ error: any Swift.Error) -> Bool {
        if let cocoa = error as? CocoaError, cocoa.code == .fileReadNoSuchFile || cocoa.code == .fileNoSuchFile {
            return true
        }
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        guard let posix = underlying, posix.domain == NSPOSIXErrorDomain else { return false }
        return posix.code == Int(POSIXErrorCode.ENOENT.rawValue) || posix.code == Int(POSIXErrorCode.ENOTDIR.rawValue)
    }

    public func state() -> State {
        guard let location else { return .absent }
        // `attributesOfItem` does not follow a final link (lstat on every platform Trail builds on).
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: location.path)
        } catch {
            if Self.isMissing(error) { return .absent }
            Self.logger.debug("Command link could not be inspected", [
                "path": .private(location.path), "reason": .private(error.localizedDescription),
            ])
            return .notTrails("unreadable: \(error.localizedDescription)")
        }
        let type = attributes[.type] as? FileAttributeType
        guard type == .typeSymbolicLink else {
            return .notTrails(type == .typeDirectory ? "a folder" : "a regular file")
        }
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: location.path) else {
            Self.logger.debug("Command link destination unreadable", ["path": .private(location.path)])
            return .notTrails("an unreadable link")
        }
        let target = URL(fileURLWithPath: destination, relativeTo: location.deletingLastPathComponent()).standardizedFileURL
        let exists = FileManager.default.fileExists(atPath: target.path)
        if exists, let executable, target.resolvingSymlinksInPath().path == executable.path {
            return .pointsHere
        }
        guard Self.isTrailCommand(target, exists: exists) else {
            return .notTrails("a link to \(target.path)")
        }
        return .pointsToAnotherTrail(target: target.path, exists: exists)
    }

    /// Whether `target` is another Trail's command, on positive evidence: named like the command
    /// and inside a Homebrew install of Trail or in an app bundle whose name starts with Trail, or a live file
    /// with Trail's `traild` beside it. Another program that happens to be called `trail` (the old
    /// Node CLI, a `trail` inside some other app, an unrelated tool) is not Trail's: never repaired,
    /// replaced or removed.
    static func isTrailCommand(_ target: URL, exists: Bool) -> Bool {
        let resolved = target.resolvingSymlinksInPath()
        let names = [target.lastPathComponent, resolved.lastPathComponent]
        guard names.contains(TrailProduct.commandName) else { return false }
        if TrailInstallationChannel.detect(executable: target) == .homebrew { return true }
        if let bundle = TrailInstallationChannel.appBundle(executable: target),
           bundle.lastPathComponent.lowercased().hasPrefix("trail") {
            return true
        }
        guard exists else { return false }
        let daemon = resolved.deletingLastPathComponent().appendingPathComponent(TrailProduct.daemonName)
        return FileManager.default.isExecutableFile(atPath: daemon.path)
    }

    /// Links this installation as the command. Refuses a translocated app, a link to a live other
    /// Trail unless `replacingAnotherTrail`, and anything that is not Trail's.
    @discardableResult
    public func install(replacingAnotherTrail: Bool = false) throws -> State {
        guard let location else { throw Error.developmentBuild }
        guard let executable else { throw Error.executableUnknown }
        if Self.isTranslocated(executable) { throw Error.translocated }
        switch state() {
        case .absent, .pointsToAnotherTrail(_, exists: false):
            break
        case .pointsHere:
            return .pointsHere
        case .pointsToAnotherTrail(let target, exists: true):
            guard replacingAnotherTrail else { throw Error.anotherTrail(target: target) }
        case .notTrails(let what):
            throw Error.notTrails(what)
        }
        try replaceAtomically(location, pointingTo: executable)
        Self.logger.debug("Command link installed", [
            "path": .private(location.path), "target": .private(executable.path),
        ])
        return state()
    }

    /// Removes a link that points here or is broken; leaves a live link to another Trail and
    /// anything not Trail's alone.
    @discardableResult
    public func remove() throws -> State {
        guard let location else { throw Error.developmentBuild }
        switch state() {
        case .absent:
            return .absent
        case .pointsHere, .pointsToAnotherTrail(_, exists: false):
            do {
                try FileManager.default.removeItem(at: location)
            } catch {
                throw Error.failed(error.localizedDescription)
            }
            Self.logger.debug("Command link removed", ["path": .private(location.path)])
            return .absent
        case .pointsToAnotherTrail(let target, exists: true):
            throw Error.anotherTrail(target: target)
        case .notTrails(let what):
            throw Error.notTrails(what)
        }
    }

    /// A broken Trail link is repaired only when the command is otherwise unavailable.
    /// Returns whether the link was changed.
    @discardableResult
    public func repairIfBroken() -> Bool {
        guard !development || environment[Self.directoryEnvironmentKey] != nil,
              // Homebrew links the command itself: a link into a versioned Cellar breaks again on
              // the next upgrade (the same refusal as `perform(.install)`).
              TrailInstallationChannel.detect(executable: executable) != .homebrew,
              case .pointsToAnotherTrail(let target, exists: false) = state(), !commandAlreadyProvided
        else { return false }
        do {
            try install()
            Self.logger.debug("Broken command link repaired", ["target": .private(target)])
            return true
        } catch {
            Self.logger.debug("Broken command link could not be repaired", [
                "target": .private(target), "reason": .private(String(describing: error)),
            ])
            return false
        }
    }

    private static let repaired = Mutex(false)

    /// What a release client calls when it starts: tries `repairIfBroken` once per process.
    public static func repairOncePerProcess(link: TrailCommandLink = TrailCommandLink()) {
        let first = repaired.withLock { done -> Bool in
            defer { done = true }
            return !done
        }
        if first { link.repairIfBroken() }
    }

    /// The app version a target inside an `.app` bundle declares; `nil` outside a bundle.
    public static func version(ofTarget target: URL) -> String? {
        let directory = target.resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = directory.deletingLastPathComponent()
        guard directory.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents" else { return nil }
        let plist = contents.appendingPathComponent("Info.plist")
        do {
            let data = try Data(contentsOf: plist)
            let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            return info?["CFBundleShortVersionString"] as? String
        } catch {
            // A removed or damaged bundle: the version is unknown, the link is still reported.
            logger.debug("Command link target version unreadable", [
                "path": .private(plist.path), "reason": .private(error.localizedDescription),
            ])
            return nil
        }
    }

    /// Run from a quarantined copy (App Translocation) or straight from a mounted disk image:
    /// a link there dangles once the copy goes away or the image is ejected.
    public static func isTranslocated(_ executable: URL) -> Bool {
        executable.path.contains("/AppTranslocation/") || executable.standardizedFileURL.path.hasPrefix("/Volumes/")
    }

    /// A temporary link in the same folder, then `rename` over the final name: a reader sees the
    /// old link or the new one, never none.
    private func replaceAtomically(_ location: URL, pointingTo executable: URL) throws {
        let directory = location.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".\(location.lastPathComponent).\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: temporary.path, withDestinationPath: executable.path)
            guard rename(temporary.path, location.path) == 0 else {
                throw Error.failed(String(cString: strerror(errno)))
            }
        } catch {
            do {
                try FileManager.default.removeItem(at: temporary)
            } catch {
                Self.logger.debug("Temporary command link left behind", ["path": .private(temporary.path)])
            }
            if let error = error as? Error { throw error }
            throw Error.failed(error.localizedDescription)
        }
    }
}
