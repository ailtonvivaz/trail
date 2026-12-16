import Foundation
import TrailRuntime

package actor AndroidApplicationProvider {
    private static let commandTimeout: UInt64 = 30_000_000_000
    private static let installTimeout: UInt64 = 180_000_000_000
    private static let commandOutputLimitBytes = 1 * 1_024 * 1_024
    private static let inventoryOutputLimitBytes = 16 * 1_024 * 1_024
    private static let nativeErrorLimit = 4_096
    private static let runnerApplicationID = "app.vivaz.trail.runner"
    private static let iconMetadataOutputLimitBytes = 64 * 1_024
    private static let iconDiagnosticLimitBytes = 256 * 1_024
    private static let iconAuthority = "app.vivaz.trail.runner.metadata"
    private static let labelsOutputLimitBytes = 4 * 1_024 * 1_024
    private static let manifestOutputLimitBytes = 4 * 1_024 * 1_024
    private static let manifestCacheLimit = 64
    /// The base APK's manifest facts by path. An update installs to a new `/data/app/~~…`
    /// folder, so a path never names two builds; the Apps tab reads details twice per open.
    private var manifestCache: [String: AndroidBinaryManifest.Facts] = [:]

    private let adbPath: String
    private let serial: String
    /// The Session's device, which keys the icon cache. Without one (tests) the serial names an
    /// emulator.
    private let deviceID: DeviceID?
    private let commandExecutor: any AndroidCommandExecuting
    private let iconCommandExecutor: any AndroidScreenshotCommandExecuting
    private var iconCache = ApplicationIconCache()
    /// The device's current user, asked once (lazily) for this Session: every package and
    /// activity command names it, so a second user the shell may not cross into (Secure Folder,
    /// a work profile) cannot fail them.
    private let userResolver = AndroidDeviceUserResolver()
    /// A physical phone gets no curated `adb reverse` set with its Session: launching a debuggable
    /// app, or opening a dev client by URL, reverses only the dev-server port that app uses.
    private let reversesApplicationDevServer: Bool

    package init(
        adbPath: String,
        serial: String,
        deviceID: DeviceID? = nil,
        commandExecutor: any AndroidCommandExecuting,
        iconCommandExecutor: any AndroidScreenshotCommandExecuting =
            AndroidSubprocessScreenshotCommandExecutor(),
        reversesApplicationDevServer: Bool = false
    ) {
        self.adbPath = adbPath
        self.serial = serial
        self.deviceID = deviceID
        self.commandExecutor = commandExecutor
        self.iconCommandExecutor = iconCommandExecutor
        self.reversesApplicationDevServer = reversesApplicationDevServer
    }

    /// Before the app starts, so its dev client finds Metro on the first try: the port the app names,
    /// or on a phone React Native's default `localhost:8081` (a fresh install names none). Any
    /// debuggable app may get here (the Runner, a native sample); `reverseIfMetro` opens the port
    /// only when Metro itself answers there, never another service of the Mac.
    private func reverseApplicationDevServer(_ applicationID: String) async {
        guard reversesApplicationDevServer,
              let server = await AndroidDevServerReverse.applicationDevServer(
                  applicationID: applicationID,
                  adbPath: adbPath,
                  serial: serial,
                  executor: commandExecutor,
                  user: await currentUser()
              ).devServer(physical: deviceID?.namespace == .androidDevice),
              server.needsReverse
        else { return }
        await AndroidDevServerReverse.reverseIfMetro(
            server, adbPath: adbPath, serial: serial, executor: commandExecutor
        )
    }

    /// At the Session's end: removes the `adb reverse` rules Trail created for this device's dev
    /// server (never one that was there before). Best effort, logged in debug.
    package func releaseDevServerReverses() async {
        await AndroidDevServerReverse.release(adbPath: adbPath, serial: serial, executor: commandExecutor)
    }

    private func currentUser() async -> AndroidDeviceUser {
        await userResolver.current(adbPath: adbPath, serial: serial, executor: commandExecutor)
    }

    private func cacheDeviceID() throws -> DeviceID {
        try deviceID ?? DeviceID(namespace: .androidEmulator, nativeIdentifier: serial)
    }

    package func listInstalledApplications() async throws -> [InstalledApplication] {
        let user = await currentUser()
        let launchableResult = try await successfulADB(
            AndroidShellCommand(
                ["cmd", "package", "query-activities"] + user.words + [
                    "--components",
                    "-a", "android.intent.action.MAIN",
                    "-c", "android.intent.category.LAUNCHER",
                ]
            ).adbArguments,
            operation: "list",
            outputLimitBytes: Self.inventoryOutputLimitBytes
        )
        let thirdPartyResult = try await successfulADB(
            AndroidShellCommand(["pm", "list", "packages"] + user.words + ["-3"]).adbArguments,
            operation: "list",
            outputLimitBytes: Self.inventoryOutputLimitBytes
        )

        let launchable = try AndroidApplicationParser.launchableApplicationIDs(
            from: launchableResult.standardOutput
        )
        let thirdParty = try AndroidApplicationParser.thirdPartyApplicationIDs(
            from: thirdPartyResult.standardOutput
        )

        let labels = try await applicationLabels()
        let listed = launchable.filter { !Self.isPrivateRunnerApplication($0) }.sorted()
        let versions = try await applicationVersions(listed.filter { thirdParty.contains($0) })
        return try listed.map { applicationID in
            try InstalledApplication(
                applicationID: applicationID,
                name: labels[applicationID] ?? applicationID,
                isSystem: !thirdParty.contains(applicationID),
                bundlePath: nil,
                version: versions[applicationID]?.version,
                build: versions[applicationID]?.build
            )
        }
    }

    /// `versionName` and `versionCode` of the user's apps, in one `dumpsys package` call per app
    /// inside one shell (the ids were validated by the package parser). `grep -m2` closes the pipe
    /// early and dumpsys then prints "Failed to write … Broken pipe", which reads as a native
    /// failure: its stderr is dropped. Best effort: without it
    /// the list still works without versions, so every failure but cancellation is logged.
    private func applicationVersions(_ applicationIDs: [String]) async throws -> [String: (version: String?, build: String?)] {
        guard !applicationIDs.isEmpty else { return [:] }
        let script = "for p in \(applicationIDs.map(AndroidShell.quoteUnlessPlain).joined(separator: " ")); do echo \"PKG $p\";"
            + " dumpsys package $p 2>/dev/null | grep -E -m2 \"versionCode=|versionName=\"; done"
        do {
            let result = try await successfulADB(
                ["shell", script],
                operation: "list",
                outputLimitBytes: Self.inventoryOutputLimitBytes
            )
            return AndroidApplicationParser.applicationVersions(from: result.standardOutput)
        } catch is CancellationError {
            throw TrailError(code: .cancelled, message: "Android application listing was cancelled.")
        } catch let error as TrailError where error.code == .cancelled {
            throw error
        } catch {
            Self.debugLog(event: "android_application_versions_unavailable", applicationID: "*", detail: "\(error)")
            return [:]
        }
    }

    /// The launcher name of each application, read from the Runner's metadata provider (the
    /// device's `PackageManager`, as the launcher shows it). Best effort: without it the list still
    /// works and names an application by its package, so every failure but cancellation is logged
    /// and yields no labels.
    private func applicationLabels() async throws -> [String: String] {
        let user = await currentUser()
        let command = AndroidScreenshotCommand(
            executable: adbPath,
            arguments: [
                "-s", serial,
                "exec-out", "content", "read",
            ] + user.arguments + [
                "--uri", "content://\(Self.iconAuthority)/application-labels",
            ],
            standardOutputLimitBytes: Self.labelsOutputLimitBytes,
            standardErrorLimitBytes: Self.iconDiagnosticLimitBytes
        )
        let result: AndroidScreenshotCommandResult
        do {
            result = try await iconCommandExecutor.run(command, timeoutNanoseconds: Self.commandTimeout)
        } catch is CancellationError {
            throw TrailError(code: .cancelled, message: "Android application listing was cancelled.")
        } catch {
            Self.debugLog(event: "android_application_labels_unavailable", applicationID: "*", detail: "\(error)")
            return [:]
        }
        try Task.checkCancellation()
        guard result.termination.succeeded, !result.standardOutputTruncated else {
            let diagnostic = String(
                decoding: (result.standardError + result.standardOutput).prefix(Self.nativeErrorLimit),
                as: UTF8.self
            )
            Self.debugLog(event: "android_application_labels_unavailable", applicationID: "*", detail: diagnostic)
            return [:]
        }
        do {
            return try AndroidApplicationParser.applicationLabels(from: result.standardOutput)
        } catch {
            Self.debugLog(
                event: "android_application_labels_malformed",
                applicationID: "*",
                detail: String(decoding: result.standardOutput.prefix(Self.nativeErrorLimit), as: UTF8.self)
            )
            return [:]
        }
    }

    /// Returns the installed package identifier, read from the APK's own manifest on the host
    /// (`AndroidAPKPackageIdentifier`; no build-tools needed) so `app install --launch` knows what
    /// to launch. An APK whose manifest cannot be read still installs; the receipt then carries no
    /// identifier and the debug log says why.
    @discardableResult
    package func installApplication(at bundleURL: URL) async throws -> String? {
        let values = try? bundleURL.resourceValues(forKeys: [.isRegularFileKey])
        guard bundleURL.isFileURL,
              bundleURL.pathExtension.caseInsensitiveCompare("apk") == .orderedSame,
              values?.isRegularFile == true
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "The APK does not exist or is not a regular file.",
                details: [.init(key: "bundlePath", value: bundleURL.path)]
            )
        }

        let applicationID = Self.readPackageIdentifier(of: bundleURL)
        let user = await currentUser()
        do {
            let result = try await successfulADB(
                ["install"] + user.arguments + ["-r", bundleURL.path],
                operation: "install",
                timeoutNanoseconds: Self.installTimeout
            )
            try requireConfirmedSuccess(result, operation: "install")
        } catch let error as TrailError {
            // The package named in the APK is the one the remediation is about.
            guard let applicationID,
                  error.details.contains(where: { $0.key == "adbCode" })
            else { throw error }
            throw TrailError(
                code: error.code,
                message: error.message,
                retryable: error.retryable,
                details: error.details + [.init(key: "applicationId", value: applicationID)],
                causes: error.causes
            )
        }
        return applicationID
    }

    private static func readPackageIdentifier(of apkURL: URL) -> String? {
        do {
            let identifier = try AndroidAPKPackageIdentifier.read(from: apkURL)
            guard AndroidApplicationParser.isValidApplicationID(identifier) else {
                debugLog(
                    event: "android_apk_package_invalid",
                    applicationID: "*",
                    detail: "manifest package=\(identifier)"
                )
                return nil
            }
            return identifier
        } catch {
            debugLog(
                event: "android_apk_package_unreadable",
                applicationID: "*",
                detail: "\(error)"
            )
            return nil
        }
    }

    package func applicationIcon(_ applicationID: String) async throws -> ApplicationIcon {
        guard AndroidApplicationParser.isValidApplicationID(applicationID) else {
            throw TrailError(
                code: .invalidArgument,
                message: "Android application icon lookup requires a valid package identifier.",
                details: [.init(key: "applicationId", value: applicationID)]
            )
        }
        do {
            try await requireInstalled(applicationID, operation: "application_icon")
        } catch let error as TrailError where error.code == .applicationNotInstalled {
            Self.debugLog(
                event: "android_application_icon_application_missing",
                applicationID: applicationID,
                detail: error.code.rawValue
            )
            return try ApplicationIcon(
                applicationID: applicationID,
                unavailable: .applicationNotInstalled
            )
        }

        let uri = Self.applicationIconURI(applicationID)
        let user = await currentUser()
        let metadata = try await successfulADB(
            AndroidShellCommand(["content", "query"] + user.words + ["--uri", .value(uri)]).adbArguments,
            operation: "application_icon_metadata",
            outputLimitBytes: Self.iconMetadataOutputLimitBytes
        )
        guard let sourceRevision = try AndroidApplicationParser.iconSourceRevision(
            from: metadata.standardOutput
        ) else {
            return try ApplicationIcon(
                applicationID: applicationID,
                unavailable: .providerUnavailable
            )
        }
        let deviceID = try cacheDeviceID()
        let cacheKey = try ApplicationIconCacheKey(
            deviceID: deviceID,
            applicationID: applicationID,
            sourceRevision: sourceRevision
        )
        if let cached = iconCache.value(for: cacheKey) {
            return cached
        }

        let command = AndroidScreenshotCommand(
            executable: adbPath,
            arguments: [
                "-s", serial,
                "exec-out", "content", "read",
            ] + user.arguments + [
                "--uri", uri,
            ],
            standardOutputLimitBytes: ApplicationIconLimits.maximumPayloadBytes,
            standardErrorLimitBytes: Self.iconDiagnosticLimitBytes
        )
        let result: AndroidScreenshotCommandResult
        do {
            result = try await iconCommandExecutor.run(
                command,
                timeoutNanoseconds: Self.commandTimeout
            )
        } catch is CancellationError {
            throw TrailError(
                code: .cancelled,
                message: "Android application icon extraction was cancelled.",
                details: [.init(key: "applicationId", value: applicationID)]
            )
        } catch let error as AndroidScreenshotCommandExecutionError {
            switch error {
            case .outputLimitExceeded:
                return try ApplicationIcon(
                    applicationID: applicationID,
                    unavailable: .payloadTooLarge
                )
            case .timedOut:
                throw TrailError(
                    code: .timeout,
                    message: "Android application icon extraction timed out.",
                    retryable: true,
                    details: [.init(key: "applicationId", value: applicationID)]
                )
            case .subprocessFailed:
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The ADB application icon command could not be executed.",
                    retryable: true,
                    details: [.init(key: "applicationId", value: applicationID)]
                )
            case .invalidOutputLimit:
                throw TrailError(
                    code: .internal,
                    message: "Android application icon extraction has an invalid output bound."
                )
            }
        }
        try Task.checkCancellation()
        guard !result.standardOutputTruncated,
              result.standardOutput.count <= ApplicationIconLimits.maximumPayloadBytes
        else {
            return try ApplicationIcon(
                applicationID: applicationID,
                unavailable: .payloadTooLarge
            )
        }
        guard !result.standardErrorTruncated,
              result.standardError.count <= Self.iconDiagnosticLimitBytes
        else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Android application icon diagnostics exceeded their bounded capture.",
                retryable: true
            )
        }
        guard result.termination.succeeded else {
            let diagnostic = String(
                decoding: (result.standardError + result.standardOutput).prefix(Self.nativeErrorLimit),
                as: UTF8.self
            )
            if Self.isADBTransportFailure(diagnostic) {
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The ADB transport became unavailable during icon extraction.",
                    retryable: true,
                    details: [
                        .init(key: "applicationId", value: applicationID),
                        .init(key: "nativeError", value: diagnostic),
                    ]
                )
            }
            Self.debugLog(
                event: "android_application_icon_provider_unavailable",
                applicationID: applicationID,
                detail: diagnostic
            )
            return try ApplicationIcon(
                applicationID: applicationID,
                unavailable: .providerUnavailable
            )
        }
        guard !result.standardOutput.isEmpty else {
            return try ApplicationIcon(
                applicationID: applicationID,
                unavailable: .iconAssetMissing
            )
        }
        guard let mediaType = ApplicationIcon.detectedMediaType(for: result.standardOutput),
              mediaType == "image/png"
        else {
            return try ApplicationIcon(
                applicationID: applicationID,
                unavailable: .invalidImage
            )
        }

        let icon = try ApplicationIcon(
            applicationID: applicationID,
            mediaType: mediaType,
            data: result.standardOutput
        )
        try iconCache.insert(icon, for: cacheKey)
        return icon
    }

    package func uninstallApplication(_ applicationID: String) async throws {
        try await requireInstalled(applicationID, operation: "uninstall")
        let user = await currentUser()
        let result = try await successfulADB(
            ["uninstall"] + user.arguments + [applicationID],
            operation: "uninstall"
        )
        try requireConfirmedSuccess(result, operation: "uninstall")
        let deviceID = try cacheDeviceID()
        iconCache.invalidate(deviceID: deviceID, applicationID: applicationID)
    }

    package func launchApplication(
        _ applicationID: String,
        options: ApplicationLaunchOptions
    ) async throws {
        guard options.arguments.isEmpty else {
            throw TrailError(
                code: .inputUnsupported,
                message: "Trail cannot pass launch arguments to an Android application.",
                details: [.init(key: "field", value: "arguments")]
            )
        }

        if options.relaunch {
            try await terminateApplication(applicationID, operation: "launch")
        }
        await reverseApplicationDevServer(applicationID)
        try await launchApplication(applicationID, operation: "launch")
    }

    package func activateApplication(_ applicationID: String) async throws {
        let pidResult = try await executeADB(
            AndroidShellCommand("pidof", .value(applicationID)).adbArguments,
            operation: "activate"
        )
        do {
            try requireRunningPID(
                pidResult,
                applicationID: applicationID,
                operation: "activate"
            )
        } catch let error as TrailError where error.code == .applicationNotRunning {
            // `pidof` uses the same empty/exit-one result for a stopped package and an absent one.
            // Preserve the fast path for a running app, then disambiguate only the negative path.
            try await requireInstalled(applicationID, operation: "activate")
            throw error
        }

        let tasksResult = try await successfulADB(
            AndroidShellCommand("dumpsys", "activity", "activities", .value(applicationID)).adbArguments,
            operation: "activate",
            outputLimitBytes: Self.inventoryOutputLimitBytes
        )
        guard let taskID = try AndroidApplicationParser.taskID(
            for: applicationID,
            in: tasksResult.standardOutput
        ) else {
            // The process is alive but the activity manager's dump names no task for this exact
            // package (a relaunch can leave the task under another affinity, and the dump format
            // varies by release). The launcher intent is what the system itself uses to bring an
            // app forward: it resumes the existing task instead of starting a second one.
            Self.debugLog(
                event: "android_activate_task_not_in_dump",
                applicationID: applicationID,
                detail: "falling back to the launcher intent"
            )
            try await launchApplication(applicationID, operation: "activate")
            return
        }

        _ = try await successfulADB(
            ["shell", "am", "task", "focus", String(taskID)],
            operation: "activate"
        )
    }

    package func terminateApplication(_ applicationID: String) async throws {
        try await terminateApplication(applicationID, operation: "terminate")
    }

    package func resetApplication(_ applicationID: String) async throws {
        try await clearApplicationData(applicationID, operation: "reset")
        try await launchApplication(applicationID, operation: "reset")
    }

    /// Quits the app and erases its data (`pm clear`); it stays installed and closed.
    package func clearApplicationData(_ applicationID: String) async throws {
        try await clearApplicationData(applicationID, operation: "clear_data")
    }

    private func clearApplicationData(_ applicationID: String, operation: String) async throws {
        try await terminateApplication(applicationID, operation: operation)
        let user = await currentUser()
        let clearResult = try await successfulADB(
            AndroidShellCommand(["pm", "clear"] + user.words + [.value(applicationID)]).adbArguments,
            operation: operation
        )
        try requireConfirmedSuccess(clearResult, operation: operation)
    }

    /// One `dumpsys package` for the dates, minimum SDK and flags; APK sizes from `pm path`;
    /// the data size (on request) through `run-as`, which only a debuggable app allows.
    package func applicationDetails(_ applicationID: String, includeDataSize: Bool) async throws -> ApplicationDetails {
        try await requireInstalled(applicationID, operation: "info")
        // The app's own block only (never the whole inventory): version, flags and dates come
        // from it, the name from the launcher labels.
        let dump = try await successfulADB(
            AndroidShellCommand("dumpsys", "package", .value(applicationID)).adbArguments,
            operation: "info",
            outputLimitBytes: Self.inventoryOutputLimitBytes
        )
        let package = AndroidApplicationParser.packageDetails(
            from: dump.standardOutput,
            timeZone: await deviceTimeZone()
        )
        let labels = try await applicationLabels()
        let application = try InstalledApplication(
            applicationID: applicationID,
            name: labels[applicationID] ?? applicationID,
            isSystem: package.isSystem,
            version: package.versionName,
            build: package.versionCode
        )
        let apks = try await apkPaths(applicationID, operation: "info")
        let bundleSize = await apkSize(apks)
        // `dumpsys` prints neither `<profileable>` nor `compileSdkVersion`: the base APK's
        // manifest tells.
        let manifest = await manifestFacts(baseAPK: apks[0])
        var buildType: ApplicationBuildType?
        switch package.debuggable {
        case true?: buildType = .debug
        case false?: buildType = manifest.map { $0.profileableByShell ? .profile : .release }
        case nil: buildType = nil
        }
        var dataSize: Int64?
        if includeDataSize, package.debuggable == true {
            dataSize = await debuggableDataSize(applicationID)
        }
        return ApplicationDetails(
            application: application,
            installedAt: package.firstInstallTime,
            updatedAt: package.lastUpdateTime,
            minimumOSVersion: package.minSdk,
            targetSDKVersion: package.targetSdk,
            compileSDKVersion: manifest?.compileSdkVersion.map(String.init),
            buildType: buildType,
            urlSchemes: package.urlSchemes,
            linkDomains: package.linkDomains,
            bundleSizeBytes: bundleSize,
            dataSizeBytes: dataSize
        )
    }

    /// Pulls the base APK and every split into `directory/<package>/`.
    package func exportApplication(_ applicationID: String, to directory: URL) async throws -> [URL] {
        let installed = try await listInstalledApplications().first { $0.applicationID == applicationID }
        if installed?.isSystem == true {
            throw TrailError(
                code: .invalidArgument,
                message: "System applications cannot be exported.",
                details: [.init(key: "applicationId", value: applicationID)]
            )
        }
        let apks = try await apkPaths(applicationID, operation: "export")
        let folder = directory.appendingPathComponent(applicationID, isDirectory: true)
        let files = apks.map { folder.appendingPathComponent(($0 as NSString).lastPathComponent) }
        try ApplicationExportDestination.prepare(directory: folder, files: files)
        do {
            for (remote, local) in zip(apks, files) {
                _ = try await successfulADB(
                    ["pull", remote, local.path],
                    operation: "export",
                    timeoutNanoseconds: Self.installTimeout
                )
            }
        } catch {
            // Half the APKs would block every retry into the same folder.
            for file in files where FileManager.default.fileExists(atPath: file.path) {
                do {
                    try FileManager.default.removeItem(at: file)
                } catch let removal {
                    Self.debugLog(event: "android_export_partial_left", applicationID: applicationID, detail: "\(file.path): \(removal)")
                }
            }
            throw error
        }
        return files
    }

    private func apkPaths(_ applicationID: String, operation: String) async throws -> [String] {
        let user = await currentUser()
        let result = try await successfulADB(
            AndroidShellCommand(["pm", "path"] + user.words + [.value(applicationID)]).adbArguments,
            operation: operation
        )
        let paths = AndroidApplicationParser.apkPaths(from: result.standardOutput)
        guard !paths.isEmpty else {
            throw TrailError(
                code: .applicationNotInstalled,
                message: "The application is not installed.",
                details: [.init(key: "applicationId", value: applicationID)]
            )
        }
        return paths
    }

    /// Best effort: a missing size leaves the field empty, logged.
    private func apkSize(_ apks: [String]) async -> Int64? {
        do {
            let words: [AndroidShellCommand.Word] = ["stat", "-c", "%s"] + apks.map { .value($0) }
            let result = try await successfulADB(AndroidShellCommand(words).adbArguments, operation: "info")
            let sizes = result.standardOutput.split(whereSeparator: \.isNewline).compactMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
            return sizes.count == apks.count ? sizes.reduce(0, +) : nil
        } catch {
            Self.debugLog(event: "android_apk_size_unavailable", applicationID: "*", detail: "\(error)")
            return nil
        }
    }

    /// The device's own time zone, which `dumpsys` prints its dates in; the Mac's when unknown.
    private func deviceTimeZone() async -> TimeZone {
        do {
            let result = try await successfulADB(["shell", "getprop", "persist.sys.timezone"], operation: "info")
            let identifier = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            if let zone = TimeZone(identifier: identifier) { return zone }
            Self.debugLog(event: "android_time_zone_unknown", applicationID: "*", detail: identifier)
        } catch {
            Self.debugLog(event: "android_time_zone_unavailable", applicationID: "*", detail: "\(error)")
        }
        return .current
    }

    /// Reads the base APK's compiled manifest (a few KB, through the device's `unzip`) for
    /// `<profileable android:shell="true">`. Nil, logged, when it cannot be read.
    private func manifestFacts(baseAPK: String) async -> AndroidBinaryManifest.Facts? {
        if let cached = manifestCache[baseAPK] { return cached }
        guard let facts = await readManifestFacts(baseAPK: baseAPK) else { return nil }
        if manifestCache.count >= Self.manifestCacheLimit { manifestCache.removeAll() }
        manifestCache[baseAPK] = facts
        return facts
    }

    private func readManifestFacts(baseAPK: String) async -> AndroidBinaryManifest.Facts? {
        let command = AndroidScreenshotCommand(
            executable: adbPath,
            arguments: ["-s", serial, "exec-out", "unzip", "-p", baseAPK, "AndroidManifest.xml"],
            standardOutputLimitBytes: Self.manifestOutputLimitBytes,
            standardErrorLimitBytes: Self.iconDiagnosticLimitBytes
        )
        do {
            let result = try await iconCommandExecutor.run(command, timeoutNanoseconds: Self.commandTimeout)
            guard result.termination.succeeded, !result.standardOutputTruncated else {
                Self.debugLog(
                    event: "android_manifest_unavailable",
                    applicationID: "*",
                    detail: String(decoding: result.standardError.prefix(Self.nativeErrorLimit), as: UTF8.self)
                )
                return nil
            }
            guard let facts = AndroidBinaryManifest.facts(result.standardOutput) else {
                Self.debugLog(event: "android_manifest_unreadable", applicationID: "*", detail: baseAPK)
                return nil
            }
            return facts
        } catch {
            Self.debugLog(event: "android_manifest_unavailable", applicationID: "*", detail: "\(error)")
            return nil
        }
    }

    private func debuggableDataSize(_ applicationID: String) async -> Int64? {
        do {
            let result = try await successfulADB(
                AndroidShellCommand("run-as", .value(applicationID), "du", "-sk", ".").adbArguments,
                operation: "info"
            )
            let kilobytes = result.standardOutput.split(whereSeparator: \.isWhitespace).first.flatMap { Int64($0) }
            return kilobytes.map { $0 * 1_024 }
        } catch {
            Self.debugLog(event: "android_data_size_unavailable", applicationID: applicationID, detail: "\(error)")
            return nil
        }
    }

    package func openURL(_ url: URL) async throws {
        if reversesApplicationDevServer, let server = AndroidDevServerReverse.devServer(openedURL: url) {
            await AndroidDevServerReverse.reverseIfMetro(
                server, adbPath: adbPath, serial: serial, executor: commandExecutor
            )
        }
        let user = await currentUser()
        _ = try await successfulActivityStart(
            // The URL is external data: the device shell would otherwise read its `&`, `;` and
            // `$(...)` as syntax (and cut a deep link at its first `&`).
            AndroidShellCommand(
                ["am", "start"] + user.words + [
                    "-W",
                    "-a", "android.intent.action.VIEW",
                    "-d", .value(url.absoluteString),
                ]
            ).adbArguments,
            operation: "open_url"
        )
    }

    private func launchApplication(
        _ applicationID: String,
        operation: String
    ) async throws {
        try await requireInstalled(applicationID, operation: operation)

        let user = await currentUser()
        let resolution = try await successfulADB(
            AndroidShellCommand(
                ["cmd", "package", "resolve-activity"] + user.words + [
                    "--components",
                    "-a", "android.intent.action.MAIN",
                    "-c", "android.intent.category.LAUNCHER",
                    .value(applicationID),
                ]
            ).adbArguments,
            operation: operation
        )
        guard let component = try AndroidApplicationParser.resolvedComponent(
            from: resolution.standardOutput,
            expectedApplicationID: applicationID
        ) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Android application has no MAIN/LAUNCHER activity.",
                details: [
                    .init(key: "operation", value: operation),
                    .init(
                        key: "nativeError",
                        value: Self.limitedNativeOutput(resolution.standardOutput)
                    ),
                ]
            )
        }

        // Same intent as a launcher tap: apps that branch on ACTION_MAIN (expo-dev-launcher
        // only loads its default bundle URL for it) open as the user would see them.
        _ = try await successfulActivityStart(
            AndroidShellCommand(
                ["am", "start"] + user.words + [
                    "-W",
                    "-a", "android.intent.action.MAIN",
                    "-c", "android.intent.category.LAUNCHER",
                    "-n", .value(component),
                ]
            ).adbArguments,
            operation: operation
        )
    }

    private func terminateApplication(
        _ applicationID: String,
        operation: String
    ) async throws {
        try await requireInstalled(applicationID, operation: operation)
        let user = await currentUser()
        _ = try await successfulADB(
            AndroidShellCommand(["am", "force-stop"] + user.words + [.value(applicationID)]).adbArguments,
            operation: operation
        )
    }

    private func requireInstalled(
        _ applicationID: String,
        operation: String
    ) async throws {
        let user = await currentUser()
        let result = try await executeADB(
            AndroidShellCommand(["pm", "path"] + user.words + [.value(applicationID)]).adbArguments,
            operation: operation
        )
        let nativeOutput = Self.nativeOutput(result)

        if !result.termination.succeeded {
            if Self.isADBTransportFailure(result) {
                throw nativeOperationError(result: result, operation: operation)
            }
            if (Self.isExitOne(result)
                && nativeOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                || Self.indicatesMissingApplication(nativeOutput)
            {
                throw Self.applicationNotInstalled(applicationID)
            }
            throw nativeOperationError(result: result, operation: operation)
        }
        if Self.containsNativeFailure(result) {
            if Self.indicatesMissingApplication(nativeOutput) {
                throw Self.applicationNotInstalled(applicationID)
            }
            throw nativeOperationError(result: result, operation: operation)
        }

        guard try AndroidApplicationParser.isInstalledPackagePathOutput(
            result.standardOutput
        ) else {
            throw Self.applicationNotInstalled(applicationID)
        }
    }

    private func requireRunningPID(
        _ result: AndroidCommandResult,
        applicationID: String,
        operation: String
    ) throws {
        let output = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        let nativeOutput = Self.nativeOutput(result)

        guard result.termination.succeeded else {
            if Self.isADBTransportFailure(result) {
                throw nativeOperationError(result: result, operation: operation)
            }
            if Self.isExitOne(result),
               nativeOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                throw Self.applicationNotRunning(applicationID)
            }
            throw nativeOperationError(result: result, operation: operation)
        }
        if Self.containsNativeFailure(result) {
            throw nativeOperationError(result: result, operation: operation)
        }
        guard !output.isEmpty else {
            throw Self.applicationNotRunning(applicationID)
        }
        guard output.split(whereSeparator: { $0.isWhitespace }).allSatisfy({ token in
            token.allSatisfy(\.isNumber) && Int(token) != nil
        }) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "pidof returned an invalid Android process identifier.",
                details: [
                    .init(key: "operation", value: operation),
                    .init(key: "nativeError", value: Self.limitedNativeOutput(output)),
                ]
            )
        }
    }

    private func successfulADB(
        _ arguments: [String],
        operation: String,
        timeoutNanoseconds: UInt64 = AndroidApplicationProvider.commandTimeout,
        outputLimitBytes: Int = AndroidApplicationProvider.commandOutputLimitBytes
    ) async throws -> AndroidCommandResult {
        let result = try await executeADB(
            arguments,
            operation: operation,
            timeoutNanoseconds: timeoutNanoseconds,
            outputLimitBytes: outputLimitBytes
        )
        guard result.termination.succeeded,
              !Self.containsNativeFailure(result)
        else {
            throw nativeOperationError(result: result, operation: operation)
        }
        return result
    }

    private func successfulActivityStart(
        _ arguments: [String],
        operation: String
    ) async throws -> AndroidCommandResult {
        let result = try await executeADB(arguments, operation: operation)
        let output = Self.nativeOutput(result)
        if Self.indicatesActivityStartTimeout(output) {
            throw TrailError(
                code: .timeout,
                message: "The Android activity did not start before ADB timed out.",
                retryable: true,
                details: [
                    .init(key: "operation", value: operation),
                    .init(key: "nativeError", value: Self.limitedNativeOutput(output)),
                ]
            )
        }
        guard result.termination.succeeded,
              !Self.containsNativeFailure(result)
        else {
            throw nativeOperationError(result: result, operation: operation)
        }
        guard Self.indicatesActivityStartSuccess(result.standardOutput) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "ADB did not confirm that the Android activity started.",
                details: [
                    .init(key: "operation", value: operation),
                    .init(key: "nativeError", value: Self.limitedNativeOutput(output)),
                ]
            )
        }
        return result
    }

    /// `result` already ended well and names no failure (`successfulADB`); the package manager must also
    /// say "Success" on a line of its own. Not always the last one: for an APK with its `.idsig`
    /// beside it, adb installs incrementally and reports the time after it.
    private func requireConfirmedSuccess(
        _ result: AndroidCommandResult,
        operation: String
    ) throws {
        let lines = result.standardOutput.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard lines.contains("Success")
        else {
            throw nativeOperationError(result: result, operation: operation)
        }
    }

    private func executeADB(
        _ arguments: [String],
        operation: String,
        timeoutNanoseconds: UInt64 = AndroidApplicationProvider.commandTimeout,
        outputLimitBytes: Int = AndroidApplicationProvider.commandOutputLimitBytes
    ) async throws -> AndroidCommandResult {
        do {
            return try await commandExecutor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial] + arguments,
                    outputLimitBytes: outputLimitBytes
                ),
                timeoutNanoseconds: timeoutNanoseconds
            )
        } catch is CancellationError {
            throw TrailError(
                code: .cancelled,
                message: "The Android application operation was cancelled.",
                details: [.init(key: "operation", value: operation)]
            )
        } catch let error as AndroidCommandExecutionError {
            let detail = TrailErrorDetail(key: "executorCode", value: error.diagnostic.code)
            switch error {
            case .timedOut:
                throw TrailError(
                    code: .timeout,
                    message: "The Android application operation timed out.",
                    retryable: true,
                    details: [.init(key: "operation", value: operation), detail]
                )
            case .subprocessFailed:
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The ADB application command could not be executed.",
                    retryable: true,
                    details: [.init(key: "operation", value: operation), detail]
                )
            case .invalidOutputLimit, .invalidEnvironmentKey:
                throw TrailError(
                    code: .internal,
                    message: "The ADB application command was configured incorrectly.",
                    details: [.init(key: "operation", value: operation), detail]
                )
            }
        } catch let error as TrailError {
            throw error
        } catch {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The ADB application command could not be executed.",
                retryable: true,
                details: [
                    .init(key: "operation", value: operation),
                    .init(key: "causeType", value: String(reflecting: type(of: error))),
                ]
            )
        }
    }

    private func nativeOperationError(
        result: AndroidCommandResult,
        operation: String
    ) -> TrailError {
        let nativeOutput = Self.nativeOutput(result)
        if Self.isADBTransportFailure(result) {
            return TrailError(
                code: .hostTransportUnavailable,
                message: "The ADB transport became unavailable during an application operation.",
                retryable: true,
                details: [
                    .init(key: "operation", value: operation),
                    .init(key: "termination", value: Self.terminationDescription(result)),
                    .init(key: "nativeError", value: Self.limitedNativeOutput(nativeOutput)),
                ]
            )
        }
        if operation == "install", let failure = Self.classifiedInstallFailure(nativeOutput) {
            return failure
        }
        let code: TrailErrorCode
        if Self.indicatesMissingApplication(nativeOutput) {
            code = .applicationNotInstalled
        } else if operation == "activate", Self.indicatesMissingTask(nativeOutput) {
            code = .applicationNotRunning
        } else {
            code = .capabilityUnavailable
        }
        return TrailError(
            code: code,
            message: "The Android application operation failed.",
            details: [
                .init(key: "operation", value: operation),
                .init(key: "nativeError", value: Self.limitedNativeOutput(nativeOutput)),
            ]
        )
    }

    /// `Failure [INSTALL_FAILED_VERSION_DOWNGRADE: Downgrade detected: ...]`: the package
    /// manager's machine code (not localized text) says why the APK was refused. Each known one
    /// becomes a specific error with a `reason` and a `remediation`. Trail never uninstalls or
    /// erases by itself to get past one: that is the user's call.
    static func classifiedInstallFailure(_ output: String) -> TrailError? {
        guard let range = output.range(
            of: #"INSTALL_(?:PARSE_)?FAILED_[A-Z0-9_]+"#,
            options: .regularExpression
        ) else { return nil }
        let adbCode = String(output[range])
        let code: TrailErrorCode
        let reason: String
        let message: String
        let remediation: String
        switch adbCode {
        case "INSTALL_FAILED_VERSION_DOWNGRADE":
            code = .invalidArgument
            reason = "version_downgrade"
            message = "The device has a newer version of this application than the APK."
            remediation = "Install an APK with a higher versionCode, or uninstall the installed "
                + "application first (that erases its data; Trail never does it by itself)."
        case "INSTALL_FAILED_UPDATE_INCOMPATIBLE", "INSTALL_FAILED_SHARED_USER_INCOMPATIBLE":
            code = .invalidArgument
            reason = "signature_mismatch"
            message = "The APK is signed with a different key than the installed application."
            remediation = "Sign the APK with the installed application's key, or uninstall the "
                + "installed application first (that erases its data; Trail never does it by itself)."
        case "INSTALL_FAILED_NO_MATCHING_ABIS":
            code = .invalidArgument
            reason = "no_matching_abis"
            message = "The APK has no native libraries for this device's CPU architecture."
            remediation = "Install a build that includes this device's ABI (for example arm64-v8a "
                + "on an Apple silicon emulator), or use an emulator image of the APK's architecture."
        case "INSTALL_FAILED_OLDER_SDK":
            code = .invalidArgument
            reason = "sdk_too_old"
            message = "The APK needs a newer Android version than this device runs."
            remediation = "Use a device image at or above the APK's minSdkVersion."
        case "INSTALL_FAILED_INSUFFICIENT_STORAGE":
            code = .capabilityUnavailable
            reason = "insufficient_storage"
            message = "The device does not have enough free storage for the APK."
            remediation = "Free space on the device (uninstall applications or wipe its data), "
                + "then install again."
        default:
            guard adbCode.hasPrefix("INSTALL_PARSE_FAILED_") else { return nil }
            code = .invalidArgument
            reason = "apk_unparseable"
            message = "The package manager could not read the APK."
            remediation = "Check that the file is a complete, valid, signed APK."
        }
        return TrailError(
            code: code,
            message: message,
            details: [
                .init(key: "operation", value: "install"),
                .init(key: "reason", value: reason),
                .init(key: "adbCode", value: adbCode),
                .init(key: "remediation", value: remediation),
                .init(key: "nativeError", value: limitedNativeOutput(output)),
            ]
        )
    }

    private static func applicationNotInstalled(_ applicationID: String) -> TrailError {
        TrailError(
            code: .applicationNotInstalled,
            message: "The Android application is not installed.",
            details: [.init(key: "applicationId", value: applicationID)]
        )
    }

    private static func applicationNotRunning(_ applicationID: String) -> TrailError {
        TrailError(
            code: .applicationNotRunning,
            message: "The Android application is not running.",
            details: [.init(key: "applicationId", value: applicationID)]
        )
    }

    private static func isPrivateRunnerApplication(_ applicationID: String) -> Bool {
        applicationID == runnerApplicationID
            || applicationID.hasPrefix(runnerApplicationID + ".")
    }

    private static func containsNativeFailure(_ result: AndroidCommandResult) -> Bool {
        let output = nativeOutput(result)
        return output.range(
            of: #"(?im)^\s*(?:error\b|failed\b|failure\b|exception occurred while executing\b|security exception\b|status:\s*timeout\b)"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func isADBTransportFailure(_ result: AndroidCommandResult) -> Bool {
        if case .signaled = result.termination { return true }
        return isADBTransportFailure(nativeOutput(result))
    }

    private static func isADBTransportFailure(_ output: String) -> Bool {
        output.range(
            of: #"device(?:\s+['\"][^'\"]+['\"])?\s+(?:offline|unauthorized|not found)|no devices?/emulators? found|more than one device/emulator|cannot connect to daemon|failed to start daemon|adb server didn't ack|protocol fault|transport(?:\s+endpoint)?\s+(?:error|closed)|connection (?:refused|reset|closed)"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func isExitOne(_ result: AndroidCommandResult) -> Bool {
        if case .exited(1) = result.termination { return true }
        return false
    }

    private static func terminationDescription(_ result: AndroidCommandResult) -> String {
        switch result.termination {
        case let .exited(code): "exit:\(code)"
        case let .signaled(signal): "signal:\(signal)"
        }
    }

    private static func indicatesActivityStartSuccess(_ output: String) -> Bool {
        output.range(
            of: #"(?im)^\s*status:\s*ok\s*$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func indicatesActivityStartTimeout(_ output: String) -> Bool {
        output.range(
            of: #"(?im)^\s*status:\s*timeout\s*$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func indicatesMissingApplication(_ output: String) -> Bool {
        output.range(
            of: #"not installed|unknown package|no such package|unable to find package|package[^\r\n]*(?:not found|does not exist)"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func indicatesMissingTask(_ output: String) -> Bool {
        output.range(
            of: #"(?:no|unknown|missing) task|task[^\r\n]*(?:not found|does not exist)"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func nativeOutput(_ result: AndroidCommandResult) -> String {
        [result.standardError, result.standardOutput]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func limitedNativeOutput(_ output: String) -> String {
        String(output.prefix(nativeErrorLimit))
    }

    private static func applicationIconURI(_ applicationID: String) -> String {
        "content://\(iconAuthority)/application-icons/\(applicationID)"
    }

    private static func debugLog(event: String, applicationID: String, detail: String) {
        let sanitizedDetail = detail
            .replacingOccurrences(of: "\n", with: " ")
            .prefix(nativeErrorLimit)
        AndroidLog.applications.debug(
            "\(event, privacy: .private)",
            ["app": .hash(applicationID), "detail": .private(String(sanitizedDetail))]
        )
    }
}

enum AndroidApplicationParser {
    private struct ApplicationLabelsPayload: Decodable {
        struct Entry: Decodable {
            let applicationID: String
            let label: String
        }

        let applications: [Entry]
    }

    /// `{"applications":[{"applicationID":…,"label":…}]}` from the Runner's metadata provider.
    /// Entries with an invalid package or a blank label are dropped, so they keep the package name.
    static func applicationLabels(from data: Data) throws -> [String: String] {
        let payload = try JSONDecoder().decode(ApplicationLabelsPayload.self, from: data)
        var labels: [String: String] = [:]
        for entry in payload.applications where isValidApplicationID(entry.applicationID) {
            let label = entry.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { continue }
            labels[entry.applicationID] = label
        }
        return labels
    }

    static func launchableApplicationIDs(from output: String) throws -> Set<String> {
        var applicationIDs: Set<String> = []
        var reportedEmpty = false

        for line in nonemptyLines(output) {
            if line == "No activities found" {
                reportedEmpty = true
                continue
            }
            guard let component = canonicalComponent(line) else {
                throw protocolMismatch(
                    message: "Android package manager returned an invalid launcher component.",
                    output: output
                )
            }
            applicationIDs.insert(component.applicationID)
        }
        guard !reportedEmpty || applicationIDs.isEmpty else {
            throw protocolMismatch(
                message: "Android package manager returned a contradictory launcher inventory.",
                output: output
            )
        }
        return applicationIDs
    }

    /// `PKG <id>` then that app's `versionCode=N …` and `versionName=X` lines, as
    /// `applicationVersions` prints them.
    static func applicationVersions(from output: String) -> [String: (version: String?, build: String?)] {
        var result: [String: (version: String?, build: String?)] = [:]
        var current: String?
        for line in nonemptyLines(output) {
            if line.hasPrefix("PKG ") {
                current = String(line.dropFirst(4))
                continue
            }
            guard let applicationID = current else { continue }
            var entry = result[applicationID] ?? (version: nil, build: nil)
            if line.hasPrefix("versionName=") {
                // The whole rest of the line: a version name may hold spaces.
                if entry.version == nil { entry.version = String(line.dropFirst("versionName=".count)) }
            } else if let field = line.split(separator: " ").first(where: { $0.hasPrefix("versionCode=") }), entry.build == nil {
                entry.build = String(field.dropFirst("versionCode=".count))
            }
            result[applicationID] = entry
        }
        return result
    }

    struct PackageDetails: Equatable {
        var firstInstallTime: Date?
        var lastUpdateTime: Date?
        var minSdk: String?
        var targetSdk: String?
        var debuggable: Bool?
        var isSystem = false
        var versionName: String?
        var versionCode: String?
        var urlSchemes: [String] = []
        var linkDomains: [String] = []
    }

    /// The first package block of `dumpsys package <id>` (a later "Hidden system packages" block
    /// repeats fields for the factory copy). Times are the device's local wall clock.
    static func packageDetails(from output: String, timeZone: TimeZone = .current) -> PackageDetails {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var details = PackageDetails()
        (details.urlSchemes, details.linkDomains) = declaredLinks(from: output)
        var inPackage = false
        for line in nonemptyLines(output) {
            if line.hasPrefix("Hidden system packages") { break }
            if line.hasPrefix("Package [") { inPackage = true }
            guard inPackage else { continue }
            if details.versionName == nil, line.hasPrefix("versionName=") {
                details.versionName = String(line.dropFirst("versionName=".count))
            }
            if details.versionCode == nil,
               let field = line.split(separator: " ").first(where: { $0.hasPrefix("versionCode=") }) {
                details.versionCode = String(field.dropFirst("versionCode=".count))
            }
            if details.firstInstallTime == nil, line.hasPrefix("firstInstallTime=") {
                details.firstInstallTime = formatter.date(from: String(line.dropFirst("firstInstallTime=".count)))
            } else if details.lastUpdateTime == nil, line.hasPrefix("lastUpdateTime=") {
                details.lastUpdateTime = formatter.date(from: String(line.dropFirst("lastUpdateTime=".count)))
            } else if details.debuggable == nil, line.hasPrefix("pkgFlags=") {
                details.debuggable = line.contains(" DEBUGGABLE ")
                details.isSystem = line.contains(" SYSTEM ")
            } else if details.minSdk == nil, line.contains("minSdk=") {
                let fields = line.split(separator: " ")
                details.minSdk = fields.first { $0.hasPrefix("minSdk=") }.map { String($0.dropFirst("minSdk=".count)) }
                details.targetSdk = fields.first { $0.hasPrefix("targetSdk=") }.map { String($0.dropFirst("targetSdk=".count)) }
            }
        }
        return details
    }

    /// `pm path` lines ("package:/data/app/.../base.apk"), base first.
    static func apkPaths(from output: String) -> [String] {
        nonemptyLines(output)
            .filter { $0.hasPrefix("package:") }
            .map { String($0.dropFirst("package:".count)) }
            .sorted { lhs, rhs in lhs.hasSuffix("/base.apk") && !rhs.hasSuffix("/base.apk") }
    }

    /// The links the app's activities accept from a browser (`BROWSABLE`), from the Activity
    /// Resolver Table of `dumpsys package <id>`: custom schemes, and the hosts of web ones.
    static func declaredLinks(from output: String) -> (schemes: [String], domains: [String]) {
        var schemes: [String] = []
        var domains: [String] = []
        var inActivities = false
        var browsable = false
        var filterSchemes: [String] = []
        var filterHosts: [String] = []

        func closeFilter() {
            defer { browsable = false; filterSchemes = []; filterHosts = [] }
            guard browsable else { return }
            for scheme in filterSchemes {
                if ["http", "https"].contains(scheme.lowercased()) {
                    for host in filterHosts where !domains.contains(host) { domains.append(host) }
                } else if !schemes.contains(scheme) {
                    schemes.append(scheme)
                }
            }
        }

        for raw in output.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if !raw.hasPrefix(" "), raw.hasSuffix(":") {
                // A top-level table: only the activities' one is about links.
                closeFilter()
                inActivities = raw == "Activity Resolver Table:"
                continue
            }
            guard inActivities else { continue }
            if line.contains(" filter ") {
                closeFilter()
            } else if line == "Category: \"android.intent.category.BROWSABLE\"" {
                browsable = true
            } else if line.hasPrefix("Scheme: \""), let value = quoted(line) {
                filterSchemes.append(value)
            } else if line.hasPrefix("Authority: \""), let value = quoted(line) {
                filterHosts.append(value)
            }
        }
        closeFilter()
        return (schemes, domains)
    }

    private static func quoted(_ line: String) -> String? {
        guard let start = line.firstIndex(of: "\"") else { return nil }
        let rest = line[line.index(after: start)...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        let value = String(rest[..<end])
        return value.isEmpty ? nil : value
    }

    static func thirdPartyApplicationIDs(from output: String) throws -> Set<String> {
        var applicationIDs: Set<String> = []
        for line in nonemptyLines(output) {
            guard line.hasPrefix("package:") else {
                throw protocolMismatch(
                    message: "Android package manager returned an invalid third-party package.",
                    output: output
                )
            }
            let applicationID = String(line.dropFirst("package:".count))
            guard isValidApplicationID(applicationID) else {
                throw protocolMismatch(
                    message: "Android package manager returned an invalid third-party package.",
                    output: output
                )
            }
            applicationIDs.insert(applicationID)
        }
        return applicationIDs
    }

    static func resolvedComponent(
        from output: String,
        expectedApplicationID: String
    ) throws -> String? {
        let lines = nonemptyLines(output)
        if lines.isEmpty || lines.allSatisfy({
            $0 == "No activity found" || $0 == "No activities found"
        }) {
            return nil
        }
        guard lines.count == 1,
              let component = canonicalComponent(lines[0]),
              component.applicationID == expectedApplicationID
        else {
            throw protocolMismatch(
                message: "Android package manager returned an invalid resolved activity.",
                output: output
            )
        }
        return component.value
    }

    static func taskID(for applicationID: String, in output: String) throws -> Int? {
        for line in nonemptyLines(output) {
            guard line.contains("Task{") || line.contains("TaskRecord{") else { continue }
            let tokens = line.split(whereSeparator: { $0.isWhitespace })
            guard tokens.contains(where: {
                taskIdentity(in: $0) == applicationID
            }) else { continue }
            guard let identifier = tokens.lazy.compactMap({ taskIdentifier(in: $0) }).first
            else {
                throw protocolMismatch(
                    message: "Android activity manager returned a task without a valid identifier.",
                    output: output
                )
            }
            return identifier
        }
        return nil
    }

    private static func taskIdentity(in token: Substring) -> String? {
        if token.hasPrefix("A=") {
            let value = token.dropFirst(2)
            let identity = value.split(separator: ":", omittingEmptySubsequences: false).last
            return identity.map {
                String($0.prefix { character in character != "}" && character != "," })
            }
        }
        if token.hasPrefix("I=") {
            let component = token.dropFirst(2)
            guard let separator = component.firstIndex(of: "/") else { return nil }
            return String(component[..<separator])
        }
        return nil
    }

    private static func taskIdentifier(in token: Substring) -> Int? {
        guard token.hasPrefix("#") else { return nil }
        let digits = token.dropFirst().prefix(while: \.isNumber)
        guard !digits.isEmpty else { return nil }
        return Int(digits)
    }

    static func isInstalledPackagePathOutput(_ output: String) throws -> Bool {
        let lines = nonemptyLines(output)
        guard !lines.isEmpty else { return false }
        for line in lines {
            guard line.hasPrefix("package:"),
                  !line.dropFirst("package:".count).isEmpty
            else {
                throw protocolMismatch(
                    message: "Android package manager returned an invalid package path.",
                    output: output
                )
            }
        }
        return true
    }

    private static func canonicalComponent(
        _ line: String
    ) -> (applicationID: String, value: String)? {
        guard line.firstIndex(of: " ") == nil,
              line.firstIndex(of: "\t") == nil,
              let separator = line.firstIndex(of: "/"),
              separator != line.startIndex,
              separator != line.index(before: line.endIndex),
              line[line.index(after: separator)...].firstIndex(of: "/") == nil
        else { return nil }

        let applicationID = String(line[..<separator])
        let activity = String(line[line.index(after: separator)...])
        guard isValidApplicationID(applicationID),
              isValidActivityName(activity)
        else { return nil }
        return (applicationID, line)
    }

    static func isValidApplicationID(_ value: String) -> Bool {
        guard !value.isEmpty,
              !value.hasPrefix("."),
              !value.hasSuffix("."),
              !value.contains("..")
        else { return false }
        return value.allSatisfy { character in
            character.isLetter || character.isNumber || character == "_" || character == "."
        }
    }

    static func iconSourceRevision(from output: String) throws -> String? {
        let lines = nonemptyLines(output)
        if lines.isEmpty || lines == ["No result found."] {
            return nil
        }
        guard lines.count == 1,
              lines[0].hasPrefix("Row: 0 ")
        else {
            throw protocolMismatch(
                message: "Android Runner returned invalid application icon metadata.",
                output: output
            )
        }
        let fields = lines[0].dropFirst("Row: 0 ".count).split(separator: ",")
        var parsed: [String: String] = [:]
        for field in fields {
            let pair = field.trimmingCharacters(in: .whitespaces)
                .split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, !pair[0].isEmpty, !pair[1].isEmpty else {
                throw protocolMismatch(
                    message: "Android Runner returned invalid application icon metadata.",
                    output: output
                )
            }
            parsed[String(pair[0])] = String(pair[1])
        }
        let expected = Set(["versionCode", "lastUpdateTime", "iconResourceID"])
        guard Set(parsed.keys) == expected,
              let versionCode = parsed["versionCode"], UInt64(versionCode) != nil,
              let lastUpdateTime = parsed["lastUpdateTime"], UInt64(lastUpdateTime) != nil,
              let iconResourceID = parsed["iconResourceID"], UInt64(iconResourceID) != nil
        else {
            throw protocolMismatch(
                message: "Android Runner returned invalid application icon metadata.",
                output: output
            )
        }
        return "\(versionCode):\(lastUpdateTime):\(iconResourceID)"
    }

    private static func isValidActivityName(_ value: String) -> Bool {
        guard !value.isEmpty, value != "." else { return false }
        return value.allSatisfy { character in
            character.isLetter || character.isNumber
                || character == "_" || character == "." || character == "$"
        }
    }

    private static func nonemptyLines(_ output: String) -> [String] {
        output.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func protocolMismatch(message: String, output: String) -> TrailError {
        TrailError(
            code: .protocolMismatch,
            message: message,
            details: [
                .init(key: "operation", value: "parse_android_application_output"),
                .init(key: "nativeError", value: String(output.prefix(4_096))),
            ]
        )
    }
}
