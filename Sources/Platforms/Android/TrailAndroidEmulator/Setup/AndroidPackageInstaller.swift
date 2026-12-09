import Foundation
import TrailAndroidShared
import TrailRuntime

/// Why installing an SDK package failed. `failureClassName` is the raw name of the shared
/// `PlatformSetupFailureClass` the caller maps to (tool, disk, integrity, unknown); the raw detail
/// stays in the debug log only.
package enum AndroidPackageInstallError: Error, Sendable, Equatable {
    case tool(detail: String)
    case disk(detail: String)
    case integrity(reason: String)
    case unknown(detail: String)

    package var failureClassName: String {
        switch self {
        case .tool: "tool"
        case .disk: "disk"
        case .integrity: "integrity"
        case .unknown: "unknown"
        }
    }

    static func classify(_ error: any Error) -> Self {
        if let error = error as? Self { return error }
        if isOutOfSpace(error) { return .disk(detail: "no space left on device") }
        return .unknown(detail: String(describing: type(of: error)))
    }

    static func isOutOfSpace(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOSPC) { return true }
        if nsError.domain == NSCocoaErrorDomain, nsError.code == CocoaError.fileWriteOutOfSpace.rawValue {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error {
            return isOutOfSpace(underlying)
        }
        return false
    }
}

/// A parsed `source.properties` (`key=value` per line, `#` comments).
package struct AndroidSourceProperties: Sendable, Equatable {
    package struct Dependency: Sendable, Equatable {
        package let path: String
        package let revision: String?
    }

    package let values: [String: String]

    package init(values: [String: String]) { self.values = values }

    package init(parsing text: String) {
        var values: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let separator = line.firstIndex(of: "=") else {
                continue
            }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { values[key] = value }
        }
        self.init(values: values)
    }

    package static func read(at url: URL) throws -> Self {
        Self(parsing: try String(contentsOf: url, encoding: .utf8))
    }

    package var revision: String? { values["Pkg.Revision"] }

    /// `Pkg.Dependencies=emulator#35.4.9` (comma separated when several).
    package var dependencies: [Dependency] {
        guard let raw = values["Pkg.Dependencies"] else { return [] }
        return raw.split(separator: ",").compactMap { entry in
            let trimmed = entry.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            let parts = trimmed.split(separator: "#", maxSplits: 1).map(String.init)
            return Dependency(path: parts[0], revision: parts.count > 1 ? parts[1] : nil)
        }
    }
}

/// Extracts a downloaded SDK package zip into `<sdk>/<path>` and swaps it in atomically.
///
/// The zip is extracted with `bsdtar` (libarchive: handles ZIP64 and AppleDouble entries; `unzip` and
/// `ditto` fail on the system image) into `<sdk>/.temp/x-<package>/`, so the SDK is untouched until
/// the extracted folder is validated. The zip and the extraction folder are deleted on every outcome:
/// the downloader keeps partials, the installer does not.
///
/// Cancellation: `AndroidSubprocessCommandExecutor` runs `Subprocess.run`, which tears the child down
/// when the calling Task is cancelled, so cancelling the install terminates `bsdtar`. The install then
/// throws `CancellationError` and the SDK stays as it was.
package struct AndroidPackageInstaller: Sendable {
    package static let bsdtarPath = "/usr/bin/bsdtar"
    package static let extractionTimeoutNanoseconds: UInt64 = 30 * 60 * 1_000_000_000

    private let executor: any AndroidCommandExecuting
    private let now: @Sendable () -> Date

    package init(
        executor: any AndroidCommandExecuting = AndroidSubprocessCommandExecutor(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.executor = executor
        self.now = now
    }

    /// `platform-tools` -> `platform-tools`; `system-images;android-36;google_apis;arm64-v8a` ->
    /// `system-images/android-36/google_apis/arm64-v8a`.
    package static func destination(forPackage path: String, sdkRoot: URL) throws -> URL {
        let components = path.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
            !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("/") })
        else {
            throw AndroidPackageInstallError.integrity(reason: "package path")
        }
        return components.reduce(sdkRoot) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    /// - Returns: the installed folder.
    /// - Throws: `AndroidPackageInstallError`, or `CancellationError` (SDK untouched).
    @discardableResult
    package func install(zip: URL, package path: String, sdkRoot: URL) async throws -> URL {
        let fileManager = FileManager.default
        let destination = try Self.destination(forPackage: path, sdkRoot: sdkRoot)
        let sanitized = Self.sanitize(path)
        let tempRoot = sdkRoot.appendingPathComponent(".temp", isDirectory: true)
        let extraction = tempRoot.appendingPathComponent("x-\(sanitized)", isDirectory: true)

        defer {
            Self.remove(zip, reason: "zip")
            Self.remove(extraction, reason: "extraction")
        }

        do {
            if fileManager.fileExists(atPath: extraction.path) {
                try fileManager.removeItem(at: extraction)
            }
            try fileManager.createDirectory(at: extraction, withIntermediateDirectories: true)
        } catch {
            AndroidPackageInstallLog.log.debug(
                "Extraction directory could not be prepared",
                ["path": .private(extraction.path), "error": .error(error)])
            throw AndroidPackageInstallError.classify(error)
        }

        try await extract(zip: zip, into: extraction)
        try Task.checkCancellation()

        let packageFolder = try Self.locateTopFolder(in: extraction)
        guard fileManager.fileExists(atPath: packageFolder.appendingPathComponent("source.properties").path)
        else {
            AndroidPackageInstallLog.log.debug(
                "Extracted package has no source.properties",
                ["package": .private(path)])
            throw AndroidPackageInstallError.integrity(reason: "source.properties")
        }

        Self.removeAppleDouble(in: packageFolder)
        await removeQuarantine(from: packageFolder)
        try Task.checkCancellation()

        try swap(new: packageFolder, into: destination, sanitized: sanitized, tempRoot: tempRoot)

        if path == "emulator" {
            await verifyCodesign(of: destination.appendingPathComponent("emulator"))
        }
        return destination
    }

    // MARK: - Steps

    private func extract(zip: URL, into directory: URL) async throws {
        let command = AndroidCommand(
            executable: Self.bsdtarPath, arguments: ["-xf", zip.path, "-C", directory.path])
        let result: AndroidCommandResult
        do {
            result = try await executor.run(command, timeoutNanoseconds: Self.extractionTimeoutNanoseconds)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AndroidPackageInstallLog.log.debug(
                "bsdtar could not run", ["error": .error(error)])
            throw AndroidPackageInstallError.tool(detail: String(describing: type(of: error)))
        }
        guard result.termination.succeeded else {
            AndroidPackageInstallLog.log.debug(
                "bsdtar failed",
                ["termination": .private("\(result.termination)"), "stderr": .private(result.standardError)])
            if result.standardError.localizedCaseInsensitiveContains("No space left on device") {
                throw AndroidPackageInstallError.disk(detail: "no space left on device")
            }
            throw AndroidPackageInstallError.tool(detail: "bsdtar \(result.termination)")
        }
    }

    /// The zip has exactly one top-level folder (`platform-tools/`, `emulator/`, `arm64-v8a/`).
    static func locateTopFolder(in extraction: URL) throws -> URL {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: extraction, includingPropertiesForKeys: [.isDirectoryKey])
        } catch {
            AndroidPackageInstallLog.log.debug(
                "Extraction directory could not be listed", ["error": .error(error)])
            throw AndroidPackageInstallError.classify(error)
        }
        let folders = entries.filter { url in
            let name = url.lastPathComponent
            guard !name.hasPrefix("._"), name != "__MACOSX", name != ".DS_Store" else { return false }
            do {
                return try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            } catch {
                AndroidPackageInstallLog.log.debug(
                    "Extracted entry type unreadable",
                    ["path": .private(url.path), "error": .error(error)])
                return false
            }
        }
        guard folders.count == 1, let folder = folders.first else {
            AndroidPackageInstallLog.log.debug(
                "Extracted package has no single top folder", ["count": .private(folders.count)])
            throw AndroidPackageInstallError.integrity(reason: "top folder")
        }
        return folder
    }

    /// Foundation hides `._*` AppleDouble files from every listing (enumerator, contentsOfDirectory,
    /// subpaths), so the walk reads the directories with POSIX `readdir`.
    private static func removeAppleDouble(in folder: URL) {
        for url in appleDoubleFiles(in: folder.path) {
            remove(url, reason: "AppleDouble")
        }
    }

    static func appleDoubleFiles(in directory: String) -> [URL] {
        guard let handle = opendir(directory) else { return [] }
        defer { closedir(handle) }
        var found: [URL] = []
        while let entry = readdir(handle) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            guard name != ".", name != ".." else { continue }
            let path = (directory as NSString).appendingPathComponent(name)
            if name.hasPrefix("._") {
                found.append(URL(fileURLWithPath: path, isDirectory: false))
            } else if Int32(entry.pointee.d_type) == DT_DIR {
                found += appleDoubleFiles(in: path)
            }
        }
        return found
    }

    private func removeQuarantine(from folder: URL) async {
        let command = AndroidCommand(
            executable: "/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", folder.path])
        do {
            let result = try await executor.run(command, timeoutNanoseconds: 120 * 1_000_000_000)
            if !result.termination.succeeded {
                AndroidPackageInstallLog.log.debug(
                    "xattr quarantine removal reported failure",
                    ["termination": .private("\(result.termination)")])
            }
        } catch {
            AndroidPackageInstallLog.log.debug(
                "xattr quarantine removal could not run", ["error": .error(error)])
        }
    }

    private func verifyCodesign(of binary: URL) async {
        let command = AndroidCommand(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", binary.path])
        do {
            let result = try await executor.run(command, timeoutNanoseconds: 120 * 1_000_000_000)
            AndroidPackageInstallLog.log.debug(
                "Emulator codesign verification",
                ["passed": .private(result.termination.succeeded), "stderr": .private(result.standardError)])
        } catch {
            AndroidPackageInstallLog.log.debug(
                "Emulator codesign verification could not run", ["error": .error(error)])
        }
    }

    /// Moves the previous install aside, renames the new folder in, then deletes the old one. If the
    /// rename fails, the old install is moved back.
    private func swap(new: URL, into destination: URL, sanitized: String, tempRoot: URL) throws {
        let fileManager = FileManager.default
        var old: URL?
        do {
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: destination.path) {
                let stamp = Int(now().timeIntervalSince1970 * 1000)
                let aside = tempRoot.appendingPathComponent("old-\(sanitized)-\(stamp)", isDirectory: true)
                try fileManager.moveItem(at: destination, to: aside)
                old = aside
            }
        } catch {
            AndroidPackageInstallLog.log.debug(
                "Previous install could not be moved aside",
                ["path": .private(destination.path), "error": .error(error)])
            throw AndroidPackageInstallError.classify(error)
        }
        do {
            try fileManager.moveItem(at: new, to: destination)
        } catch {
            AndroidPackageInstallLog.log.debug(
                "New install could not be moved into place",
                ["path": .private(destination.path), "error": .error(error)])
            if let old {
                do {
                    try fileManager.moveItem(at: old, to: destination)
                } catch {
                    AndroidPackageInstallLog.log.debug(
                        "Previous install could not be restored",
                        ["path": .private(old.path), "error": .error(error)])
                }
            }
            throw AndroidPackageInstallError.classify(error)
        }
        if let old { Self.remove(old, reason: "old install") }
    }

    static func sanitize(_ path: String) -> String {
        String(path.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" ? $0 : "_" })
    }

    private static func remove(_ url: URL, reason: String) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            AndroidPackageInstallLog.log.debug(
                "Cleanup failed",
                ["what": .private(reason), "path": .private(url.path), "error": .error(error)])
        }
    }
}

/// Debug log of the install. Paths are private.
enum AndroidPackageInstallLog {
    static let log = TrailLogger(.android, "setup.install")
}
