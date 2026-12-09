#!/usr/bin/env swift

import CryptoKit
import Darwin
import Foundation

private let reportSchemaVersion = 1
private let temporaryHomePrefix = "trail-non-interference."

private enum VerificationError: Error, CustomStringConvertible {
    case usage(String)
    case invalidPath(String)
    case io(String)
    case invalidRegistry(String)

    var description: String {
        switch self {
        case let .usage(message), let .invalidPath(message), let .io(message),
             let .invalidRegistry(message):
            return message
        }
    }
}

private struct Options {
    let trailBinary: URL
    let daemonBinary: URL
    let deviceID: String
    let legacyHome: URL
    let legacyRegistry: URL
    let legacyConfig: URL
    let legacyLock: URL
    let legacyCaches: [URL]
    let temporaryParent: URL
    let report: URL?
    let timeout: TimeInterval

    static func parse(_ arguments: [String]) throws -> Options {
        var trailBinary: String?
        var daemonBinary: String?
        var deviceID: String?
        var legacyHome: String?
        var legacyRegistry: String?
        var legacyConfig: String?
        var legacyLock: String?
        var legacyCaches: [String] = []
        var temporaryParent: String?
        var report: String?
        var timeout: TimeInterval = 15

        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--help", "-h":
                throw VerificationError.usage(Self.usage)
            case "--trail-bin", "--traild-bin", "--device", "--legacy-home", "--legacy-registry",
                 "--legacy-config", "--legacy-lock", "--legacy-cache", "--temporary-parent",
                 "--report", "--timeout-seconds":
                guard index + 1 < arguments.count else {
                    throw VerificationError.usage("Missing value for \(argument).\n\n\(Self.usage)")
                }
                let value = arguments[index + 1]
                switch argument {
                case "--trail-bin": trailBinary = value
                case "--traild-bin": daemonBinary = value
                case "--device": deviceID = value
                case "--legacy-home": legacyHome = value
                case "--legacy-registry": legacyRegistry = value
                case "--legacy-config": legacyConfig = value
                case "--legacy-lock": legacyLock = value
                case "--legacy-cache": legacyCaches.append(value)
                case "--temporary-parent": temporaryParent = value
                case "--report": report = value
                case "--timeout-seconds":
                    guard let parsed = TimeInterval(value), parsed > 0, parsed <= 120 else {
                        throw VerificationError.usage(
                            "--timeout-seconds must be greater than zero and at most 120."
                        )
                    }
                    timeout = parsed
                default: preconditionFailure("unhandled argument")
                }
                index += 2
            default:
                throw VerificationError.usage("Unknown argument: \(argument)\n\n\(Self.usage)")
            }
        }

        guard let trailBinary else {
            throw VerificationError.usage("--trail-bin is required.\n\n\(Self.usage)")
        }
        guard let deviceID, !deviceID.isEmpty,
              !deviceID.unicodeScalars.contains(where: CharacterSet.newlines.contains)
        else {
            throw VerificationError.usage("--device is required and must be one line.\n\n\(Self.usage)")
        }

        let environment = ProcessInfo.processInfo.environment
        let resolvedLegacyHome = canonicalURL(
            legacyHome ?? environment["TRAIL_HOME"] ?? "~/.trail"
        )
        try rejectFilesystemRoot(resolvedLegacyHome, label: "legacy home")

        let resolvedTrail = canonicalURL(trailBinary)
        let resolvedDaemon = canonicalURL(
            daemonBinary
                ?? resolvedTrail.deletingLastPathComponent()
                    .appendingPathComponent("traild", isDirectory: false).path
        )
        let resolvedRegistry = canonicalURL(
            legacyRegistry
                ?? resolvedLegacyHome.appendingPathComponent("daemon.json", isDirectory: false).path
        )
        let resolvedConfig = canonicalURL(
            legacyConfig
                ?? resolvedLegacyHome.appendingPathComponent("config.json", isDirectory: false).path
        )
        let resolvedLock = canonicalURL(
            legacyLock
                ?? resolvedLegacyHome.appendingPathComponent("daemon.lock", isDirectory: false).path
        )
        let resolvedCaches = (legacyCaches.isEmpty
            ? [
                resolvedLegacyHome.appendingPathComponent("cache", isDirectory: true).path,
                resolvedLegacyHome.appendingPathComponent("apple-runner", isDirectory: true).path,
            ]
            : legacyCaches
        ).map(canonicalURL)
        let resolvedTemporaryParent = canonicalURL(temporaryParent ?? NSTemporaryDirectory())
        let resolvedReport = report.flatMap { $0 == "-" ? nil : canonicalURL($0) }

        guard FileManager.default.isExecutableFile(atPath: resolvedTrail.path) else {
            throw VerificationError.invalidPath(
                "Trail CLI is missing or not executable: \(resolvedTrail.path)"
            )
        }
        guard FileManager.default.isExecutableFile(atPath: resolvedDaemon.path) else {
            throw VerificationError.invalidPath(
                "Trail daemon is missing or not executable: \(resolvedDaemon.path)"
            )
        }
        try requireOwnedDirectory(resolvedTemporaryParent, label: "temporary parent")

        let protectedPaths = [
            resolvedLegacyHome,
            resolvedRegistry,
            resolvedConfig,
            resolvedLock,
        ] + resolvedCaches
        if protectedPaths.contains(where: {
            isSameOrDescendant(resolvedTemporaryParent, of: $0)
        }) {
            throw VerificationError.invalidPath(
                "The temporary parent must not be inside protected legacy state."
            )
        }
        if let resolvedReport, protectedPaths.contains(where: {
            isSameOrDescendant(resolvedReport, of: $0)
        }) {
            throw VerificationError.invalidPath(
                "The report path must not overlap protected legacy state."
            )
        }

        return Options(
            trailBinary: resolvedTrail,
            daemonBinary: resolvedDaemon,
            deviceID: deviceID,
            legacyHome: resolvedLegacyHome,
            legacyRegistry: resolvedRegistry,
            legacyConfig: resolvedConfig,
            legacyLock: resolvedLock,
            legacyCaches: resolvedCaches,
            temporaryParent: resolvedTemporaryParent,
            report: resolvedReport,
            timeout: timeout
        )
    }

    static let usage = """
    Usage:
      verify-non-interference.swift \\
        --trail-bin PATH \\
        --device ID \\
        [--traild-bin PATH] \\
        [--legacy-home PATH] \\
        [--legacy-registry PATH] \\
        [--legacy-config PATH] \\
        [--legacy-lock PATH] \\
        [--legacy-cache PATH ...] \\
        [--temporary-parent PATH] \\
        [--report PATH|-] \\
        [--timeout-seconds 15]

    Defaults:
      legacy home      TRAIL_HOME when set, otherwise ~/.trail
      legacy registry  <legacy-home>/daemon.json
      legacy config    <legacy-home>/config.json
      legacy lock      <legacy-home>/daemon.lock
      legacy caches    <legacy-home>/cache and <legacy-home>/apple-runner
      traild            sibling of --trail-bin
      report            stdout
    """
}

private struct StateFingerprint: Codable, Equatable {
    let path: String
    let exists: Bool
    let kind: String
    let sha256: String?
    let entryCount: Int
    let regularFileBytes: UInt64
}

private struct ProcessIdentity: Codable, Equatable {
    let state: String
    let pid: Int32?
    let processStartIdentity: String?
    let reason: String?
}

private struct LegacyRegistryIdentity: Codable, Equatable {
    let state: String
    let pid: Int32?
    let port: Int?
    let bootID: String?
    let process: ProcessIdentity
}

private struct LegacyState: Codable {
    let registry: StateFingerprint
    let config: StateFingerprint
    let lock: StateFingerprint
    let caches: [StateFingerprint]
    let registeredDaemon: LegacyRegistryIdentity
}

private struct CommandObservation: Codable {
    let name: String
    let arguments: [String]
    let exitCode: Int32
    let stdoutSHA256: String
    let stdoutBytes: Int
    let stderrSHA256: String
    let stderrBytes: Int
}

private struct NewRegistryIdentity {
    let pid: Int32
    let processStartIdentity: String
    let daemonBootID: String
    let tokenURL: URL
    let port: Int
}

private struct NewDaemonObservation: Codable {
    let temporaryHome: String?
    let registryPath: String?
    let tokenPath: String?
    let registryBeforeStatusAbsent: Bool
    let statusBeforeWasReadOnly: Bool
    let registryPublished: Bool
    let tokenPublished: Bool
    let processMatchedRegistry: Bool
    let sessionProbeDeviceID: String?
    let sessionProbePassed: Bool
    let registeredPID: Int32?
    let registeredPort: Int?
    let registeredBootID: String?
    let registryRemovedAfterStop: Bool
    let tokenRemovedAfterStop: Bool
    let processRemovedAfterStop: Bool
    let temporaryHomeRemoved: Bool
    let commands: [CommandObservation]
}

private struct CheckResult: Codable {
    let id: String
    let passed: Bool
    let detail: String
}

private struct VerificationReport: Codable {
    let schemaVersion: Int
    let generatedAt: String
    let platform: String
    let passed: Bool
    let assumptions: [String]
    let legacyBefore: LegacyState?
    let legacyAfter: LegacyState?
    let newDaemon: NewDaemonObservation
    let checks: [CheckResult]
    let errors: [String]
}

private struct MutableNewDaemonObservation {
    var temporaryHome: String?
    var registryPath: String?
    var tokenPath: String?
    var registryBeforeStatusAbsent = false
    var statusBeforeWasReadOnly = false
    var registryPublished = false
    var tokenPublished = false
    var processMatchedRegistry = false
    var sessionProbeDeviceID: String?
    var sessionProbePassed = false
    var registeredPID: Int32?
    var registeredPort: Int?
    var registeredBootID: String?
    var registryRemovedAfterStop = false
    var tokenRemovedAfterStop = false
    var processRemovedAfterStop = false
    var temporaryHomeRemoved = false
    var commands: [CommandObservation] = []

    func frozen() -> NewDaemonObservation {
        NewDaemonObservation(
            temporaryHome: temporaryHome,
            registryPath: registryPath,
            tokenPath: tokenPath,
            registryBeforeStatusAbsent: registryBeforeStatusAbsent,
            statusBeforeWasReadOnly: statusBeforeWasReadOnly,
            registryPublished: registryPublished,
            tokenPublished: tokenPublished,
            processMatchedRegistry: processMatchedRegistry,
            sessionProbeDeviceID: sessionProbeDeviceID,
            sessionProbePassed: sessionProbePassed,
            registeredPID: registeredPID,
            registeredPort: registeredPort,
            registeredBootID: registeredBootID,
            registryRemovedAfterStop: registryRemovedAfterStop,
            tokenRemovedAfterStop: tokenRemovedAfterStop,
            processRemovedAfterStop: processRemovedAfterStop,
            temporaryHomeRemoved: temporaryHomeRemoved,
            commands: commands
        )
    }
}

private func canonicalURL(_ rawPath: String) -> URL {
    let expanded: String
    if rawPath == "~" {
        expanded = FileManager.default.homeDirectoryForCurrentUser.path
    } else if rawPath.hasPrefix("~/") {
        expanded = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(String(rawPath.dropFirst(2))).path
    } else {
        expanded = rawPath
    }

    let absolute: URL
    if expanded.hasPrefix("/") {
        absolute = URL(fileURLWithPath: expanded)
    } else {
        absolute = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(expanded)
    }
    let standardized = absolute.standardizedFileURL
    if FileManager.default.fileExists(atPath: standardized.path) {
        return standardized.resolvingSymlinksInPath()
    }
    let parent = standardized.deletingLastPathComponent().resolvingSymlinksInPath()
    return parent.appendingPathComponent(standardized.lastPathComponent).standardizedFileURL
}

private func rejectFilesystemRoot(_ url: URL, label: String) throws {
    guard url.standardizedFileURL.path != "/" else {
        throw VerificationError.invalidPath("The \(label) cannot be the filesystem root.")
    }
}

private func isSameOrDescendant(_ candidate: URL, of ancestor: URL) -> Bool {
    let candidatePath = candidate.standardizedFileURL.path
    let ancestorPath = ancestor.standardizedFileURL.path
    return candidatePath == ancestorPath || candidatePath.hasPrefix(ancestorPath + "/")
}

private func requireOwnedDirectory(_ url: URL, label: String) throws {
    var information = stat()
    guard lstat(url.path, &information) == 0,
          information.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
          information.st_uid == geteuid()
    else {
        throw VerificationError.invalidPath(
            "The \(label) must be an existing directory owned by the current user: \(url.path)"
        )
    }
}

private func makeTemporaryHome(parent: URL) throws -> URL {
    var template = Array(
        parent.appendingPathComponent(temporaryHomePrefix + "XXXXXX", isDirectory: true)
            .path.utf8CString
    )
    guard let created = mkdtemp(&template) else {
        throw VerificationError.io("mkdtemp failed with errno \(errno).")
    }
    let url = canonicalURL(String(cString: created))
    guard url.deletingLastPathComponent().standardizedFileURL == parent.standardizedFileURL,
          url.lastPathComponent.hasPrefix(temporaryHomePrefix)
    else {
        throw VerificationError.io("mkdtemp returned a path outside the requested parent.")
    }
    try requireOwnedDirectory(url, label: "temporary Trail home")
    return url
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func update(_ hasher: inout SHA256, with string: String) {
    let data = Data(string.utf8)
    var length = UInt64(data.count).bigEndian
    withUnsafeBytes(of: &length) { hasher.update(data: Data($0)) }
    hasher.update(data: data)
}

private func fileType(_ mode: mode_t) -> String {
    switch mode & mode_t(S_IFMT) {
    case mode_t(S_IFREG): return "file"
    case mode_t(S_IFDIR): return "directory"
    case mode_t(S_IFLNK): return "symlink"
    case mode_t(S_IFSOCK): return "socket"
    case mode_t(S_IFIFO): return "fifo"
    case mode_t(S_IFCHR): return "character-device"
    case mode_t(S_IFBLK): return "block-device"
    default: return "unknown"
    }
}

private func fingerprint(_ root: URL) throws -> StateFingerprint {
    var rootInformation = stat()
    guard lstat(root.path, &rootInformation) == 0 else {
        if errno == ENOENT {
            return StateFingerprint(
                path: root.path,
                exists: false,
                kind: "absent",
                sha256: nil,
                entryCount: 0,
                regularFileBytes: 0
            )
        }
        throw VerificationError.io("lstat failed for \(root.path) with errno \(errno).")
    }

    var entries = [root]
    if rootInformation.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) {
        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, error in
                enumerationError = error
                return false
            }
        ) else {
            throw VerificationError.io("Could not enumerate \(root.path).")
        }
        while let entry = enumerator.nextObject() as? URL {
            entries.append(entry)
        }
        if let enumerationError {
            throw VerificationError.io(
                "Could not enumerate \(root.path): \(String(describing: enumerationError))"
            )
        }
    }

    entries.sort {
        relativePath($0, root: root).utf8.lexicographicallyPrecedes(
            relativePath($1, root: root).utf8
        )
    }

    var hasher = SHA256()
    var regularFileBytes: UInt64 = 0
    for entry in entries {
        var information = stat()
        guard lstat(entry.path, &information) == 0 else {
            throw VerificationError.io("lstat failed for \(entry.path) with errno \(errno).")
        }
        let type = fileType(information.st_mode)
        update(&hasher, with: relativePath(entry, root: root))
        update(&hasher, with: type)
        update(&hasher, with: String(information.st_mode & 0o7_777))
        update(&hasher, with: String(information.st_uid))
        update(&hasher, with: String(information.st_gid))
        update(&hasher, with: String(information.st_dev))
        update(&hasher, with: String(information.st_ino))
        update(&hasher, with: String(information.st_size))
        update(&hasher, with: String(information.st_mtimespec.tv_sec))
        update(&hasher, with: String(information.st_mtimespec.tv_nsec))
        update(&hasher, with: String(information.st_ctimespec.tv_sec))
        update(&hasher, with: String(information.st_ctimespec.tv_nsec))

        if type == "file" {
            let handle = try FileHandle(forReadingFrom: entry)
            var contentHasher = SHA256()
            var byteCount: UInt64 = 0
            while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
                contentHasher.update(data: chunk)
                byteCount += UInt64(chunk.count)
            }
            try handle.close()
            regularFileBytes += byteCount
            update(
                &hasher,
                with: contentHasher.finalize().map { String(format: "%02x", $0) }.joined()
            )
        } else if type == "symlink" {
            let destination = try FileManager.default.destinationOfSymbolicLink(atPath: entry.path)
            update(&hasher, with: destination)
        }
    }

    return StateFingerprint(
        path: root.path,
        exists: true,
        kind: fileType(rootInformation.st_mode),
        sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
        entryCount: entries.count,
        regularFileBytes: regularFileBytes
    )
}

private func relativePath(_ entry: URL, root: URL) -> String {
    if entry.standardizedFileURL == root.standardizedFileURL { return "." }
    let prefix = root.standardizedFileURL.path + "/"
    let path = entry.standardizedFileURL.path
    return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
}

private func processIdentity(pid: Int32) -> ProcessIdentity {
    guard pid > 0 else {
        return ProcessIdentity(
            state: "indeterminate",
            pid: pid,
            processStartIdentity: nil,
            reason: "non_positive_pid"
        )
    }

    var information = proc_bsdinfo()
    let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
    let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &information, expectedSize)
    if read == expectedSize, information.pbi_pid == UInt32(pid) {
        return ProcessIdentity(
            state: "running",
            pid: pid,
            processStartIdentity:
                "darwin:\(pid):\(information.pbi_start_tvsec):\(information.pbi_start_tvusec)",
            reason: nil
        )
    }
    if kill(pid, 0) == -1, errno == ESRCH {
        return ProcessIdentity(
            state: "not_running",
            pid: pid,
            processStartIdentity: nil,
            reason: nil
        )
    }
    return ProcessIdentity(
        state: "indeterminate",
        pid: pid,
        processStartIdentity: nil,
        reason: "proc_pidinfo_failed_errno_\(errno)"
    )
}

private func readJSONObject(_ url: URL, maximumBytes: Int = 1_048_576) throws -> [String: Any] {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard let size = attributes[.size] as? NSNumber, size.intValue <= maximumBytes else {
        throw VerificationError.invalidRegistry("JSON file exceeds the verification size limit.")
    }
    let data = try Data(contentsOf: url, options: [.mappedIfSafe])
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw VerificationError.invalidRegistry("JSON root is not an object.")
    }
    return object
}

private func int32(_ value: Any?) -> Int32? {
    guard let number = value as? NSNumber else { return nil }
    let value = number.int64Value
    guard value > 0, value <= Int64(Int32.max) else { return nil }
    return Int32(value)
}

private func integer(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber else { return nil }
    return number.intValue
}

private func legacyRegistryIdentity(_ url: URL) -> LegacyRegistryIdentity {
    guard FileManager.default.fileExists(atPath: url.path) else {
        return LegacyRegistryIdentity(
            state: "absent",
            pid: nil,
            port: nil,
            bootID: nil,
            process: ProcessIdentity(
                state: "unregistered",
                pid: nil,
                processStartIdentity: nil,
                reason: nil
            )
        )
    }
    do {
        let object = try readJSONObject(url)
        guard let pid = int32(object["pid"]),
              let port = integer(object["port"]),
              (1...65_535).contains(port)
        else {
            throw VerificationError.invalidRegistry("Legacy registry has no valid pid/port.")
        }
        return LegacyRegistryIdentity(
            state: "valid",
            pid: pid,
            port: port,
            bootID: object["bootId"] as? String,
            process: processIdentity(pid: pid)
        )
    } catch {
        return LegacyRegistryIdentity(
            state: "invalid",
            pid: nil,
            port: nil,
            bootID: nil,
            process: ProcessIdentity(
                state: "indeterminate",
                pid: nil,
                processStartIdentity: nil,
                reason: "legacy_registry_unreadable"
            )
        )
    }
}

private func captureLegacyState(_ options: Options) throws -> LegacyState {
    LegacyState(
        registry: try fingerprint(options.legacyRegistry),
        config: try fingerprint(options.legacyConfig),
        lock: try fingerprint(options.legacyLock),
        caches: try options.legacyCaches.map(fingerprint),
        registeredDaemon: legacyRegistryIdentity(options.legacyRegistry)
    )
}

private func parseNewRegistry(_ registryURL: URL, temporaryHome: URL) throws
    -> NewRegistryIdentity
{
    let object = try readJSONObject(registryURL, maximumBytes: 65_536)
    guard integer(object["schemaVersion"]) == 1,
          let pid = int32(object["pid"]),
          let startIdentity = object["processStartIdentity"] as? String,
          startIdentity.hasPrefix("darwin:\(pid):"),
          let daemonBootID = object["daemonBootId"] as? String,
          !daemonBootID.isEmpty,
          let baseURLText = object["baseUrl"] as? String,
          let baseURL = URL(string: baseURLText),
          baseURL.scheme == "http",
          baseURL.host == "127.0.0.1",
          let port = baseURL.port,
          let tokenRelativePath = object["tokenRelativePath"] as? String
    else {
        throw VerificationError.invalidRegistry("The Trail registry identity is invalid.")
    }

    let runtimeRoot = temporaryHome.appendingPathComponent("runtime", isDirectory: true)
        .standardizedFileURL
    let credentialsRoot = runtimeRoot.appendingPathComponent("credentials", isDirectory: true)
        .standardizedFileURL
    let tokenURL = runtimeRoot.appendingPathComponent(tokenRelativePath, isDirectory: false)
        .standardizedFileURL
    guard isSameOrDescendant(tokenURL, of: credentialsRoot),
          tokenURL.deletingLastPathComponent() == credentialsRoot,
          tokenURL.pathExtension == "token"
    else {
        throw VerificationError.invalidRegistry("The Trail token path escapes its namespace.")
    }

    return NewRegistryIdentity(
        pid: pid,
        processStartIdentity: startIdentity,
        daemonBootID: daemonBootID,
        tokenURL: tokenURL,
        port: port
    )
}

private func runTrail(
    name: String,
    arguments: [String],
    options: Options,
    temporaryHome: URL
) throws -> (CommandObservation, String) {
    var environment = ProcessInfo.processInfo.environment
    environment["TRAIL_HOME"] = options.legacyHome.path
    environment["TRAIL_HOME"] = temporaryHome.path
    environment["TRAIL_DAEMON_EXECUTABLE"] = options.daemonBinary.path
    environment.removeValue(forKey: "TRAIL_DAEMON_MANAGED")

    let process = Process()
    process.executableURL = options.trailBinary
    process.arguments = arguments
    process.environment = environment
    let standardOutput = Pipe()
    let standardError = Pipe()
    process.standardOutput = standardOutput
    process.standardError = standardError
    try process.run()
    process.waitUntilExit()
    let output = standardOutput.fileHandleForReading.readDataToEndOfFile()
    let error = standardError.fileHandleForReading.readDataToEndOfFile()
    let observation = CommandObservation(
        name: name,
        arguments: arguments,
        exitCode: process.terminationStatus,
        stdoutSHA256: sha256Hex(output),
        stdoutBytes: output.count,
        stderrSHA256: sha256Hex(error),
        stderrBytes: error.count
    )
    return (observation, String(data: output, encoding: .utf8) ?? "")
}

private func isSuccessfulReleasedProbe(_ output: String, expectedDeviceID: String) -> Bool {
    guard let data = output.data(using: .utf8),
          let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          envelope["schemaVersion"] as? Int == 1,
          envelope["command"] as? String == "session.probe",
          envelope["status"] as? String == "success",
          let payload = envelope["data"] as? [String: Any],
          payload["released"] as? Bool == true,
          let session = payload["session"] as? [String: Any],
          session["deviceId"] as? String == expectedDeviceID
    else {
        return false
    }
    return true
}

private func processWasRemoved(_ expected: NewRegistryIdentity) -> Bool {
    let observed = processIdentity(pid: expected.pid)
    if observed.state == "not_running" { return true }
    if observed.state == "running" {
        return observed.processStartIdentity != expected.processStartIdentity
    }
    return false
}

private func waitForNewDaemonCleanup(
    registryURL: URL,
    registry: NewRegistryIdentity,
    timeout: TimeInterval
) -> (registryRemoved: Bool, tokenRemoved: Bool, processRemoved: Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        let registryRemoved = !FileManager.default.fileExists(atPath: registryURL.path)
        let tokenRemoved = !FileManager.default.fileExists(atPath: registry.tokenURL.path)
        let processRemoved = processWasRemoved(registry)
        if registryRemoved, tokenRemoved, processRemoved {
            return (true, true, true)
        }
        usleep(50_000)
    } while Date() < deadline

    return (
        !FileManager.default.fileExists(atPath: registryURL.path),
        !FileManager.default.fileExists(atPath: registry.tokenURL.path),
        processWasRemoved(registry)
    )
}

private func removeOwnedTemporaryHome(_ home: URL, parent: URL) throws {
    guard home.deletingLastPathComponent().standardizedFileURL == parent.standardizedFileURL,
          home.lastPathComponent.hasPrefix(temporaryHomePrefix)
    else {
        throw VerificationError.invalidPath("Refusing to remove an unowned temporary path.")
    }
    try requireOwnedDirectory(home, label: "temporary Trail home")
    try FileManager.default.removeItem(at: home)
    guard !FileManager.default.fileExists(atPath: home.path) else {
        throw VerificationError.io("The temporary Trail home still exists after cleanup.")
    }
}

private func check(_ id: String, _ passed: Bool, _ detail: String) -> CheckResult {
    CheckResult(id: id, passed: passed, detail: detail)
}

private func execute(options: Options) -> VerificationReport {
    var errors: [String] = []
    var observation = MutableNewDaemonObservation()
    var legacyBefore: LegacyState?
    var legacyAfter: LegacyState?
    var temporaryHome: URL?
    var newRegistry: NewRegistryIdentity?

    do {
        legacyBefore = try captureLegacyState(options)
        if legacyBefore?.registeredDaemon.state == "invalid" {
            errors.append("legacy_registry_identity_is_invalid")
        }
        if legacyBefore?.registeredDaemon.process.state == "indeterminate" {
            errors.append("legacy_process_identity_is_indeterminate")
        }
    } catch {
        errors.append("legacy_snapshot_before_failed: \(String(describing: error))")
    }

    if errors.isEmpty {
        do {
            let created = try makeTemporaryHome(parent: options.temporaryParent)
            temporaryHome = created
            observation.temporaryHome = created.path
            let protectedPaths = [
                options.legacyHome,
                options.legacyRegistry,
                options.legacyConfig,
                options.legacyLock,
            ] + options.legacyCaches
            guard !protectedPaths.contains(where: {
                isSameOrDescendant(created, of: $0) || isSameOrDescendant($0, of: created)
            }) else {
                throw VerificationError.invalidPath(
                    "The temporary Trail home overlaps protected legacy state."
                )
            }

            let registryURL = created.appendingPathComponent(
                "runtime/registry-v1.json",
                isDirectory: false
            )
            observation.registryPath = registryURL.path
            observation.registryBeforeStatusAbsent = !FileManager.default.fileExists(
                atPath: registryURL.path
            )
            let beforeStatusFingerprint = try fingerprint(created)

            let (statusBefore, statusBeforeText) = try runTrail(
                name: "daemon.status.before",
                arguments: ["daemon", "status"],
                options: options,
                temporaryHome: created
            )
            observation.commands.append(statusBefore)
            let afterStatusFingerprint = try fingerprint(created)
            observation.statusBeforeWasReadOnly = beforeStatusFingerprint == afterStatusFingerprint
                && statusBefore.exitCode == 0
                && statusBeforeText.lowercased().contains("stopped")
            if !observation.statusBeforeWasReadOnly {
                errors.append("daemon_status_before_was_not_read_only_or_stopped")
            }

            let (start, _) = try runTrail(
                name: "daemon.start",
                arguments: ["daemon", "start"],
                options: options,
                temporaryHome: created
            )
            observation.commands.append(start)
            if start.exitCode != 0 {
                errors.append("daemon_start_failed_exit_\(start.exitCode)")
            }

            if FileManager.default.fileExists(atPath: registryURL.path) {
                let parsed = try parseNewRegistry(registryURL, temporaryHome: created)
                newRegistry = parsed
                observation.registryPublished = true
                observation.registeredPID = parsed.pid
                observation.registeredPort = parsed.port
                observation.registeredBootID = parsed.daemonBootID
                observation.tokenPath = parsed.tokenURL.path
                observation.tokenPublished = FileManager.default.fileExists(
                    atPath: parsed.tokenURL.path
                )
                observation.processMatchedRegistry = processIdentity(pid: parsed.pid)
                    .processStartIdentity == parsed.processStartIdentity
            } else {
                errors.append("new_registry_was_not_published")
            }
            if !observation.tokenPublished {
                errors.append("new_token_was_not_published")
            }
            if !observation.processMatchedRegistry {
                errors.append("new_process_identity_did_not_match_registry")
            }

            observation.sessionProbeDeviceID = options.deviceID
            let (probe, probeText) = try runTrail(
                name: "session.probe",
                arguments: ["session", "probe", "--device", options.deviceID, "--json"],
                options: options,
                temporaryHome: created
            )
            observation.commands.append(probe)
            observation.sessionProbePassed = probe.exitCode == 0
                && isSuccessfulReleasedProbe(probeText, expectedDeviceID: options.deviceID)
            if !observation.sessionProbePassed {
                errors.append("session_probe_did_not_complete_and_release")
            }

            let (stop, _) = try runTrail(
                name: "daemon.stop",
                arguments: ["daemon", "stop"],
                options: options,
                temporaryHome: created
            )
            observation.commands.append(stop)
            if stop.exitCode != 0 {
                errors.append("daemon_stop_failed_exit_\(stop.exitCode)")
            }

            if let parsed = newRegistry {
                let cleanup = waitForNewDaemonCleanup(
                    registryURL: registryURL,
                    registry: parsed,
                    timeout: options.timeout
                )
                observation.registryRemovedAfterStop = cleanup.registryRemoved
                observation.tokenRemovedAfterStop = cleanup.tokenRemoved
                observation.processRemovedAfterStop = cleanup.processRemoved
            }

            let (statusAfter, statusAfterText) = try runTrail(
                name: "daemon.status.after",
                arguments: ["daemon", "status"],
                options: options,
                temporaryHome: created
            )
            observation.commands.append(statusAfter)
            if statusAfter.exitCode != 0 || !statusAfterText.lowercased().contains("stopped") {
                errors.append("daemon_status_after_was_not_stopped")
            }
        } catch {
            errors.append("new_daemon_verification_failed: \(String(describing: error))")
        }
    }

    // If a step above failed after publishing the isolated daemon, make one authenticated,
    // namespace-scoped stop attempt. This never addresses the legacy daemon or its PID.
    if let created = temporaryHome,
       let parsed = newRegistry,
       !processWasRemoved(parsed)
    {
        do {
            let (cleanupStop, _) = try runTrail(
                name: "daemon.stop.cleanup",
                arguments: ["daemon", "stop"],
                options: options,
                temporaryHome: created
            )
            observation.commands.append(cleanupStop)
            let cleanup = waitForNewDaemonCleanup(
                registryURL: created.appendingPathComponent("runtime/registry-v1.json"),
                registry: parsed,
                timeout: options.timeout
            )
            observation.registryRemovedAfterStop = cleanup.registryRemoved
            observation.tokenRemovedAfterStop = cleanup.tokenRemoved
            observation.processRemovedAfterStop = cleanup.processRemoved
        } catch {
            errors.append("isolated_daemon_cleanup_stop_failed: \(String(describing: error))")
        }
    }

    do {
        legacyAfter = try captureLegacyState(options)
    } catch {
        errors.append("legacy_snapshot_after_failed: \(String(describing: error))")
    }

    var checks: [CheckResult] = []
    if let before = legacyBefore, let after = legacyAfter {
        checks.append(check(
            "legacy.registry.unchanged",
            before.registry == after.registry,
            "Legacy daemon.json fingerprint is identical before and after."
        ))
        checks.append(check(
            "legacy.config.unchanged",
            before.config == after.config,
            "Legacy config.json fingerprint is identical before and after."
        ))
        checks.append(check(
            "legacy.lock.unchanged",
            before.lock == after.lock,
            "Legacy daemon.lock fingerprint is identical before and after."
        ))
        checks.append(check(
            "legacy.caches.unchanged",
            before.caches == after.caches,
            "All explicitly protected legacy cache fingerprints are identical."
        ))
        checks.append(check(
            "legacy.registry_identity.unchanged",
            before.registeredDaemon == after.registeredDaemon,
            "Legacy PID, port, boot ID and Darwin process-start identity are identical."
        ))
    } else {
        checks.append(check(
            "legacy.snapshots.complete",
            false,
            "Both legacy snapshots are required."
        ))
    }

    checks.append(check(
        "next.status.read_only",
        observation.registryBeforeStatusAbsent && observation.statusBeforeWasReadOnly,
        "Status observed stopped without creating or changing isolated state."
    ))
    checks.append(check(
        "next.registry.published",
        observation.registryPublished,
        "The isolated daemon published registry-v1.json."
    ))
    checks.append(check(
        "next.token.published",
        observation.tokenPublished,
        "The isolated daemon published a per-boot token inside TRAIL_HOME."
    ))
    checks.append(check(
        "next.process.identity",
        observation.processMatchedRegistry,
        "The live process matched the registry's Darwin process-start identity."
    ))
    checks.append(check(
        "next.session.probe_released",
        observation.sessionProbePassed,
        "A finite Session completed a functional round-trip and reported released=true."
    ))
    checks.append(check(
        "next.registry.removed",
        observation.registryRemovedAfterStop,
        "registry-v1.json was absent after authenticated shutdown."
    ))
    checks.append(check(
        "next.token.removed",
        observation.tokenRemovedAfterStop,
        "The exact registered token was absent after authenticated shutdown."
    ))
    checks.append(check(
        "next.process.removed",
        observation.processRemovedAfterStop,
        "The exact registered process identity was no longer running after shutdown."
    ))

    if let created = temporaryHome {
        let startWasAttempted = observation.commands.contains { $0.name == "daemon.start" }
        if observation.processRemovedAfterStop || (!startWasAttempted && newRegistry == nil) {
            do {
                try removeOwnedTemporaryHome(created, parent: options.temporaryParent)
                observation.temporaryHomeRemoved = true
            } catch {
                errors.append("temporary_home_cleanup_failed: \(String(describing: error))")
            }
        } else {
            errors.append("temporary_home_retained_because_new_process_cleanup_is_unproven")
        }
    }
    checks.append(check(
        "next.temporary_home.removed",
        observation.temporaryHomeRemoved,
        "Only the exact mkdtemp-owned Trail home was removed."
    ))

    let passed = errors.isEmpty && checks.allSatisfy(\.passed)
    return VerificationReport(
        schemaVersion: reportSchemaVersion,
        generatedAt: ISO8601DateFormatter().string(from: Date()),
        platform: "macos",
        passed: passed,
        assumptions: [
            "The legacy daemon is identified only from its read-only registry PID and Darwin process-start identity.",
            "Concurrent legacy activity that changes protected state is reported as interference and fails the gate.",
            "Fingerprints include paths, POSIX identity/metadata and complete regular-file contents without following symlinks.",
            "The harness never invokes a legacy command, sends a legacy request, or signals a legacy PID.",
            "The new daemon is stopped only through the authenticated CLI bound to the isolated TRAIL_HOME.",
            "The Session portion is one finite probe against the explicit --device; no persistent hold is created.",
        ],
        legacyBefore: legacyBefore,
        legacyAfter: legacyAfter,
        newDaemon: observation.frozen(),
        checks: checks,
        errors: errors
    )
}

private func writeReport(_ report: VerificationReport, to destination: URL?) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(report)
    data.append(0x0A)
    if let destination {
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try data.write(to: destination, options: [.atomic])
        try FileHandle.standardError.write(
            contentsOf: Data("Non-interference report: \(destination.path)\n".utf8)
        )
    } else {
        try FileHandle.standardOutput.write(contentsOf: data)
    }
}

do {
    let options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
    let report = execute(options: options)
    try writeReport(report, to: options.report)
    Darwin.exit(report.passed ? EXIT_SUCCESS : EXIT_FAILURE)
} catch let error as VerificationError {
    try? FileHandle.standardError.write(contentsOf: Data("\(error.description)\n".utf8))
    Darwin.exit(EX_USAGE)
} catch {
    try? FileHandle.standardError.write(
        contentsOf: Data("Non-interference harness failed: \(String(describing: error))\n".utf8)
    )
    Darwin.exit(EXIT_FAILURE)
}
