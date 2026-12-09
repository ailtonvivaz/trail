import CryptoKit
import Foundation
import TrailRuntime

actor IOSSimulatorApplicationProvider {
    private static let commandTimeout: UInt64 = 30_000_000_000
    private static let installTimeout: UInt64 = 180_000_000_000
    private static let containerUUID = try! NSRegularExpression(
        pattern: "^[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$"
    )

    private let deviceID: DeviceID
    private let xcrunPath: String
    private let commandExecutor: any SimulatorCommandExecuting
    private var iconCache = ApplicationIconCache()

    private let featureGate: SimulatorFeatureGate?

    init(
        deviceID: DeviceID,
        xcrunPath: String,
        commandExecutor: any SimulatorCommandExecuting,
        featureGate: SimulatorFeatureGate? = nil
    ) {
        self.deviceID = deviceID
        self.xcrunPath = xcrunPath
        self.commandExecutor = commandExecutor
        self.featureGate = featureGate
    }

    /// Every user app, and the system apps the home screen shows (as on Android, only apps with
    /// a launcher entry): extensions, posters, CarPlay and system services stay out. When the
    /// home screen cannot be read, every system app is listed.
    func listInstalledApplications() async throws -> [InstalledApplication] {
        let root = try await installedApplicationRecords()
        let homeScreen = homeScreenApplicationIDs()
        return try root.compactMap { applicationID, rawValue in
            guard let info = rawValue as? [String: Any] else { return nil }
            let application = try Self.installedApplication(applicationID: applicationID, info: info)
            if application.isSystem, let homeScreen, !homeScreen.contains(applicationID) { return nil }
            return application
        }
    }

    /// Every installed record, the system apps the list leaves out too.
    func isApplicationInstalled(_ applicationID: String) async throws -> Bool {
        return try await installedApplicationRecords()[applicationID] is [String: Any]
    }

    /// The bundle ids SpringBoard keeps on the home screen and in the dock, from the device's
    /// `IconState.plist`; nil when the file is missing or unreadable (logged).
    private func homeScreenApplicationIDs() -> Set<String>? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices", isDirectory: true)
            .appendingPathComponent(deviceID.nativeIdentifier, isDirectory: true)
            .appendingPathComponent("data/Library/SpringBoard/IconState.plist", isDirectory: false)
        do {
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            guard data.count <= 4 * 1_024 * 1_024 else {
                IOSSimulatorLog.runtime.debug("IconState.plist too large: \(data.count, privacy: .public) bytes")
                return nil
            }
            let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            let ids = Self.homeScreenApplicationIDs(iconState: plist)
            return ids.isEmpty ? nil : ids
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Home screen unreadable, listing every system app: \(error: error)"
            )
            return nil
        }
    }

    /// Every string of the icon state (pages, dock, folders, widget stacks). Widgets name their
    /// extension (`com.apple.mobilecal.CalendarWidgetExtension`), never a system app on their own.
    nonisolated static func homeScreenApplicationIDs(iconState: Any) -> Set<String> {
        var ids: Set<String> = []
        var pending: [Any] = [iconState]
        var visited = 0
        while let value = pending.popLast(), visited < 100_000 {
            visited += 1
            switch value {
            case let string as String: ids.insert(string)
            case let array as [Any]: pending.append(contentsOf: array)
            case let dictionary as [String: Any]: pending.append(contentsOf: dictionary.values)
            default: break
            }
        }
        return ids
    }

    private static func installedApplication(
        applicationID: String,
        info: [String: Any]
    ) throws -> InstalledApplication {
        let name = (info["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleName"] as? String)
            ?? applicationID
        return try InstalledApplication(
            applicationID: applicationID,
            name: name,
            isSystem: (info["ApplicationType"] as? String) != "User",
            bundlePath: info["Path"] as? String,
            version: info["CFBundleShortVersionString"] as? String,
            build: info["CFBundleVersion"] as? String
        )
    }

    func applicationIcon(_ applicationID: String) async throws -> ApplicationIcon {
        let root = try await installedApplicationRecords()
        guard let info = root[applicationID] as? [String: Any] else {
            return try ApplicationIcon(
                applicationID: applicationID,
                unavailable: .applicationNotInstalled
            )
        }
        return try resolveApplicationIcon(applicationID: applicationID, info: info)
    }

    /// Installs a simulator `.app`, or the `.app` inside an `.ipa`. A device-only build is
    /// rejected before simctl, whose own failure for it does not say why.
    /// Returns the installed app's bundle identifier, read from the `.app` that was installed.
    @discardableResult
    func installApplication(at artifactURL: URL) async throws -> String? {
        switch try IOSSimulatorApplicationArtifact.kind(of: artifactURL) {
        case .applicationBundle:
            return try await installBundle(at: artifactURL)
        case .archive:
            let extraction = try IOSSimulatorApplicationArtifact.makeExtractionDirectory()
            defer { IOSSimulatorApplicationArtifact.removeExtractionDirectory(extraction) }
            let result = try await commandExecutor.run(
                SimulatorCommand(
                    executable: "/usr/bin/ditto",
                    arguments: ["-x", "-k", artifactURL.path, extraction.path],
                    outputLimitBytes: 64 * 1_024
                ),
                timeoutNanoseconds: Self.installTimeout
            )
            guard result.termination.succeeded else {
                throw IOSSimulatorApplicationArtifact.unreadableArchive(
                    artifactURL,
                    nativeError: result.standardError.isEmpty ? result.standardOutput : result.standardError
                )
            }
            return try await installBundle(
                at: IOSSimulatorApplicationArtifact.payloadApplication(in: extraction, archive: artifactURL)
            )
        }
    }

    private func installBundle(at bundleURL: URL) async throws -> String? {
        try IOSSimulatorApplicationArtifact.validateSimulatorBundle(bundleURL)
        // Read before simctl: an .ipa's extraction is gone once the install returns.
        let applicationID = IOSSimulatorApplicationArtifact.bundleIdentifier(of: bundleURL)
        _ = try await simctl(
            ["install", deviceID.nativeIdentifier, bundleURL.path],
            timeoutNanoseconds: Self.installTimeout
        )
        // Read while the bundle is still on disk: an .ipa's extraction is removed right after.
        await noticeFeaturesTheAppDeclares(bundleURL: bundleURL, applicationID: applicationID)
        return applicationID
    }

    /// Best effort, and never in the way of an install: a guess about an app cannot be a reason
    /// to fail installing it.
    private func noticeFeaturesTheAppDeclares(
        bundleURL: URL,
        applicationID: String?
    ) async {
        guard let featureGate, let applicationID else { return }
        let evidence = await SimulatorAppFeatureInference(commandExecutor: commandExecutor)
            .inspect(bundleURL: bundleURL)
        await featureGate.raiseApplicationNotices(
            evidence,
            bundleID: applicationID,
            udid: deviceID.nativeIdentifier
        )
    }

    func uninstallApplication(_ applicationID: String) async throws {
        _ = try await simctl(["uninstall", deviceID.nativeIdentifier, applicationID])
        iconCache.invalidate(deviceID: deviceID, applicationID: applicationID)
    }

    func launchApplication(
        _ applicationID: String,
        options: ApplicationLaunchOptions
    ) async throws {
        if options.relaunch {
            try await terminateApplication(applicationID)
        }
        _ = try await simctl(
            ["launch", deviceID.nativeIdentifier, applicationID] + options.arguments
        )
    }

    /// Brings a running application forward without relaunching it. The guest's launchd is the
    /// truth for "runs": an app's `UIKitApplication:<id>[…]` job exists only while its process
    /// does. `simctl launch` of a running app only foregrounds it — measured on iOS 27.2, the pid
    /// stays and it takes ~0.3s, against ~0.5s for the launchd read.
    func activateApplication(_ applicationID: String) async throws {
        let jobs = try await simctl(["spawn", deviceID.nativeIdentifier, "launchctl", "list"])
        guard Self.isRunning(applicationID, launchdJobs: jobs.standardOutput) else {
            let installed = try await installedApplicationRecords()[applicationID] != nil
            throw TrailError(
                code: installed ? .applicationNotRunning : .applicationNotInstalled,
                message: installed
                    ? "The application is not running; launch it before activating it."
                    : "The application is not installed.",
                details: [.init(key: "applicationId", value: applicationID)]
            )
        }
        _ = try await simctl(["launch", deviceID.nativeIdentifier, applicationID])
    }

    /// Whether `launchctl list` (pid, status, label per line) holds a live job of the app.
    static func isRunning(_ applicationID: String, launchdJobs: String) -> Bool {
        let label = "UIKitApplication:\(applicationID)["
        return launchdJobs.split(separator: "\n").contains { line in
            let columns = line.split(separator: "\t", maxSplits: 2)
            guard columns.count == 3, Int(columns[0]) != nil else { return false }
            return columns[2].hasPrefix(label)
        }
    }

    func terminateApplication(_ applicationID: String) async throws {
        do {
            _ = try await simctl(["terminate", deviceID.nativeIdentifier, applicationID])
        } catch let error as TrailError {
            let native = error.details.first(where: { $0.key == "nativeError" })?.value ?? ""
            guard native.range(
                of: "not currently running|found nothing to terminate",
                options: [.regularExpression, .caseInsensitive]
            ) != nil else { throw error }
        }
    }

    func resetApplication(_ applicationID: String) async throws {
        try await clearApplicationData(applicationID)
        try await launchApplication(applicationID, options: .init())
    }

    /// Quits the app and empties its data container; the app stays installed and closed.
    func clearApplicationData(_ applicationID: String) async throws {
        try await terminateApplication(applicationID)
        let containerURL = try await dataContainerURL(applicationID)
        try Self.clearDataContainer(containerURL, deviceUDID: deviceID.nativeIdentifier)
    }

    func applicationDetails(_ applicationID: String, includeDataSize: Bool) async throws -> ApplicationDetails {
        let root = try await installedApplicationRecords()
        guard let info = root[applicationID] as? [String: Any] else {
            throw TrailError(
                code: .applicationNotInstalled,
                message: "The application is not installed.",
                details: [.init(key: "applicationId", value: applicationID)]
            )
        }
        let application = try Self.installedApplication(applicationID: applicationID, info: info)
        let bundleURL = (info["Path"] as? String).map { URL(fileURLWithPath: $0, isDirectory: true) }
        // A system app's data lives in the shared system containers, never offered.
        var dataURL: URL?
        if !application.isSystem {
            do {
                dataURL = try await dataContainerURL(applicationID)
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "No data container for \(applicationID, privacy: .hash): \(error: error)"
                )
            }
        }
        let dataContainer = dataURL
        return await Task.detached(priority: .utility) {
            let plist = bundleURL.flatMap {
                NSDictionary(contentsOf: $0.appendingPathComponent("Info.plist")) as? [String: Any]
            }
            let entitlements = bundleURL.map(SimulatorAppEntitlements.read(bundle:)) ?? .unknown
            // The data container survives updates (the bundle moves to a new folder on each one),
            // but it is made at the first launch: the install is the earlier of the two.
            let bundleCreated = bundleURL.flatMap(Self.creationDate(of:))
            let installedAt = [dataContainer.flatMap(Self.creationDate(of:)), bundleCreated].compactMap { $0 }.min()
            return ApplicationDetails(
                application: application,
                installedAt: installedAt,
                updatedAt: bundleCreated,
                minimumOSVersion: plist?["MinimumOSVersion"] as? String,
                targetSDKVersion: plist?["DTPlatformVersion"] as? String,
                xcodeVersion: (plist?["DTXcode"] as? String).flatMap(Self.xcodeVersion(dtXcode:)),
                xcodeBuild: plist?["DTXcodeBuild"] as? String,
                buildType: entitlements.debuggable.map { $0 ? .debug : .release },
                urlSchemes: Self.urlSchemes(infoPlist: plist ?? [:]),
                linkDomains: entitlements.linkDomains,
                bundleSizeBytes: bundleURL.flatMap(Self.directorySize(of:)),
                dataSizeBytes: includeDataSize ? dataContainer.flatMap(Self.directorySize(of:)) : nil,
                dataContainerPath: dataContainer?.path
            )
        }.value
    }

    /// `DTXcode` packs the version in four digits, "2620" for 26.2 and "1501" for 15.0.1.
    nonisolated static func xcodeVersion(dtXcode: String) -> String? {
        let digits = dtXcode.trimmingCharacters(in: .whitespaces)
        guard digits.count == 4, digits.allSatisfy(\.isASCII), let major = Int(digits.prefix(2)),
              let minor = Int(String(digits.dropFirst(2).prefix(1))), let patch = Int(String(digits.suffix(1)))
        else { return nil }
        return patch == 0 ? "\(major).\(minor)" : "\(major).\(minor).\(patch)"
    }

    /// `CFBundleURLSchemes` of every `CFBundleURLTypes` entry, without web schemes.
    nonisolated static func urlSchemes(infoPlist: [String: Any]) -> [String] {
        let types = infoPlist["CFBundleURLTypes"] as? [[String: Any]] ?? []
        var schemes: [String] = []
        for type in types {
            for scheme in type["CFBundleURLSchemes"] as? [String] ?? []
            where !["http", "https"].contains(scheme.lowercased()) && !schemes.contains(scheme) {
                schemes.append(scheme)
            }
        }
        return schemes
    }

    /// Copies the installed `.app` into `directory` (never over an existing file).
    func exportApplication(_ applicationID: String, to directory: URL) async throws -> [URL] {
        let root = try await installedApplicationRecords()
        guard let info = root[applicationID] as? [String: Any],
              let path = info["Path"] as? String
        else {
            throw TrailError(
                code: .applicationNotInstalled,
                message: "The application is not installed.",
                details: [.init(key: "applicationId", value: applicationID)]
            )
        }
        if (info["ApplicationType"] as? String) != "User" {
            throw TrailError(
                code: .invalidArgument,
                message: "System applications cannot be exported.",
                details: [.init(key: "applicationId", value: applicationID)]
            )
        }
        let source = URL(fileURLWithPath: path, isDirectory: true)
        let destination = directory.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        try ApplicationExportDestination.prepare(directory: directory, files: [destination])
        let result = try await commandExecutor.run(
            SimulatorCommand(
                executable: "/usr/bin/ditto",
                arguments: [source.path, destination.path],
                outputLimitBytes: 64 * 1_024
            ),
            timeoutNanoseconds: Self.installTimeout
        )
        guard result.termination.succeeded else {
            // A half-copied bundle would block every retry into the same folder.
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Partial export left at \(destination.path, privacy: .private): \(error: error)"
                )
            }
            throw TrailError(
                code: .internal,
                message: "The application could not be copied.",
                details: [
                    .init(key: "operation", value: "export"),
                    .init(key: "nativeError", value: String(result.standardError.prefix(4_096))),
                ]
            )
        }
        return [destination]
    }

    private func dataContainerURL(_ applicationID: String) async throws -> URL {
        let result = try await simctl([
            "get_app_container", deviceID.nativeIdentifier, applicationID, "data",
        ])
        return URL(
            fileURLWithPath: result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines),
            isDirectory: true
        )
    }

    nonisolated static func creationDate(of url: URL) -> Date? {
        do {
            return try url.resourceValues(forKeys: [.creationDateKey]).creationDate
        } catch {
            IOSSimulatorLog.runtime.debug(
                "No creation date for \(url.path, privacy: .private): \(error: error)"
            )
            return nil
        }
    }

    /// Allocated size of everything under `url`, or nil when it cannot be read.
    nonisolated static func directorySize(of url: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { failedURL, error in
                IOSSimulatorLog.runtime.debug(
                    "Size walk skipped \(failedURL.path, privacy: .private): \(error: error)"
                )
                return true
            }
        ) else { return nil }
        var total: Int64 = 0
        var unreadable = 0
        for case let file as URL in enumerator {
            do {
                let values = try file.resourceValues(forKeys: keys)
                guard values.isRegularFile == true else { continue }
                total += Int64(values.totalFileAllocatedSize ?? 0)
            } catch {
                unreadable += 1
            }
        }
        if unreadable > 0 {
            // One line for the walk, not one per file: the size leaves those files out.
            IOSSimulatorLog.runtime.debug(
                "Size walk of \(url.path, privacy: .private) skipped \(unreadable, privacy: .public) unreadable files"
            )
        }
        return total
    }

    /// A custom scheme always reaches its app. An `https` link is only a universal link while
    /// `swcd` runs; without it the guest just opens Safari, which looks like the app ignoring
    /// its own link — so that one is refused and explained instead.
    func openURL(_ url: URL) async throws {
        if let featureGate, Self.isWebLink(url) {
            try await featureGate.requireFeatures(
                for: .openUniversalLink,
                udid: deviceID.nativeIdentifier
            )
        }
        _ = try await simctl(["openurl", deviceID.nativeIdentifier, url.absoluteString])
    }

    static func isWebLink(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https": true
        default: false
        }
    }

    private func simctl(
        _ arguments: [String],
        timeoutNanoseconds: UInt64 = IOSSimulatorApplicationProvider.commandTimeout,
        outputLimitBytes: Int = 1 * 1_024 * 1_024
    ) async throws -> SimulatorCommandResult {
        let result = try await commandExecutor.run(
            SimulatorCommand(
                executable: xcrunPath,
                arguments: ["simctl"] + arguments,
                outputLimitBytes: outputLimitBytes
            ),
            timeoutNanoseconds: timeoutNanoseconds
        )
        guard result.termination.succeeded else {
            let nativeError = result.standardError.isEmpty
                ? result.standardOutput
                : result.standardError
            throw TrailError(
                code: Self.errorCode(for: nativeError),
                message: "The iOS Simulator application operation failed.",
                retryable: false,
                details: [
                    .init(key: "operation", value: arguments.first ?? "simctl"),
                    .init(key: "nativeError", value: String(nativeError.prefix(4_096))),
                ]
            )
        }
        return result
    }

    private func installedApplicationRecords() async throws -> [String: Any] {
        let result = try await simctl(
            ["listapps", deviceID.nativeIdentifier],
            outputLimitBytes: 16 * 1_024 * 1_024
        )
        guard let data = result.standardOutput.data(using: .utf8),
              let root = try PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              ) as? [String: Any]
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "simctl listapps returned an invalid property list."
            )
        }
        return root
    }

    private func resolveApplicationIcon(
        applicationID: String,
        info: [String: Any]
    ) throws -> ApplicationIcon {
        guard let bundleURL = Self.bundleURL(info: info) else {
            return try ApplicationIcon(
                applicationID: applicationID,
                unavailable: .providerUnavailable
            )
        }

        let bundleValues: URLResourceValues
        do {
            bundleValues = try bundleURL.resourceValues(forKeys: [
                .isDirectoryKey,
                .isSymbolicLinkKey,
            ])
        } catch {
            Self.debugLog(
                event: "ios_application_icon_bundle_metadata_failed",
                applicationID: applicationID,
                error: error
            )
            return try ApplicationIcon(
                applicationID: applicationID,
                unavailable: .iconAssetUnreadable
            )
        }
        guard bundleValues.isDirectory == true, bundleValues.isSymbolicLink != true else {
            return try ApplicationIcon(
                applicationID: applicationID,
                unavailable: .iconAssetUnreadable
            )
        }

        let plist = Self.readBundlePlist(bundleURL: bundleURL, applicationID: applicationID)
            ?? info
        let declaredNames = Self.declaredIconNames(in: plist)
        var candidates = Self.declaredIconCandidates(
            names: declaredNames,
            bundleURL: bundleURL
        )
        do {
            candidates.append(contentsOf: try Self.fallbackIconCandidates(bundleURL: bundleURL))
        } catch {
            Self.debugLog(
                event: "ios_application_icon_directory_scan_failed",
                applicationID: applicationID,
                error: error
            )
            if candidates.isEmpty {
                return try ApplicationIcon(
                    applicationID: applicationID,
                    unavailable: .iconAssetUnreadable
                )
            }
        }
        candidates = Self.deduplicated(candidates)

        var sawOversizedAsset = false
        var sawUnreadableAsset = false
        var sawInvalidImage = false
        for candidate in candidates {
            let values: URLResourceValues
            do {
                values = try candidate.resourceValues(forKeys: [
                    .contentModificationDateKey,
                    .fileSizeKey,
                    .isRegularFileKey,
                    .isSymbolicLinkKey,
                ])
            } catch {
                if FileManager.default.fileExists(atPath: candidate.path) {
                    sawUnreadableAsset = true
                    Self.debugLog(
                        event: "ios_application_icon_asset_metadata_failed",
                        applicationID: applicationID,
                        error: error
                    )
                }
                continue
            }
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            guard let fileSize = values.fileSize, fileSize > 0 else {
                sawUnreadableAsset = true
                continue
            }
            guard fileSize <= ApplicationIconLimits.maximumPayloadBytes else {
                sawOversizedAsset = true
                continue
            }

            let sourceRevision = Self.sourceRevision(
                bundleURL: bundleURL,
                candidate: candidate,
                fileSize: fileSize,
                modificationDate: values.contentModificationDate
            )
            let cacheKey = try ApplicationIconCacheKey(
                deviceID: deviceID,
                applicationID: applicationID,
                sourceRevision: sourceRevision
            )
            if let cached = iconCache.value(for: cacheKey) {
                return cached
            }

            let data: Data
            do {
                data = try Data(contentsOf: candidate, options: [.mappedIfSafe])
            } catch {
                sawUnreadableAsset = true
                Self.debugLog(
                    event: "ios_application_icon_asset_read_failed",
                    applicationID: applicationID,
                    error: error
                )
                continue
            }
            guard data.count == fileSize,
                  data.count <= ApplicationIconLimits.maximumPayloadBytes
            else {
                sawUnreadableAsset = true
                continue
            }
            guard let mediaType = ApplicationIcon.detectedMediaType(for: data) else {
                sawInvalidImage = true
                continue
            }

            let icon = try ApplicationIcon(
                applicationID: applicationID,
                mediaType: mediaType,
                data: data
            )
            try iconCache.insert(icon, for: cacheKey)
            return icon
        }

        let reason: ApplicationIconUnavailableReason
        if sawOversizedAsset {
            reason = .payloadTooLarge
        } else if sawUnreadableAsset {
            reason = .iconAssetUnreadable
        } else if sawInvalidImage {
            reason = .invalidImage
        } else if declaredNames.isEmpty {
            reason = .iconNotDeclared
        } else {
            reason = .iconAssetMissing
        }
        return try ApplicationIcon(applicationID: applicationID, unavailable: reason)
    }

    private static func bundleURL(info: [String: Any]) -> URL? {
        if let path = info["Path"] as? String, !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
        if let value = info["Bundle"] as? String,
           let url = URL(string: value),
           url.isFileURL
        {
            return url.standardizedFileURL
        }
        return nil
    }

    private static func readBundlePlist(
        bundleURL: URL,
        applicationID: String
    ) -> [String: Any]? {
        let plistURL = bundleURL.appendingPathComponent("Info.plist", isDirectory: false)
        guard FileManager.default.fileExists(atPath: plistURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: plistURL, options: [.mappedIfSafe])
            guard data.count <= 2 * 1_024 * 1_024 else { return nil }
            return try PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) as? [String: Any]
        } catch {
            debugLog(
                event: "ios_application_icon_plist_read_failed",
                applicationID: applicationID,
                error: error
            )
            return nil
        }
    }

    private static func declaredIconNames(in plist: [String: Any]) -> [String] {
        var names: [String] = []
        for rootKey in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            guard let root = plist[rootKey] as? [String: Any],
                  let primary = root["CFBundlePrimaryIcon"] as? [String: Any]
            else { continue }
            if let name = primary["CFBundleIconName"] as? String {
                names.append(name)
            }
            if let files = primary["CFBundleIconFiles"] as? [String] {
                names.append(contentsOf: files)
            }
        }
        if let files = plist["CFBundleIconFiles"] as? [String] {
            names.append(contentsOf: files)
        }
        return Array(Set(names.filter(Self.isSafeIconBaseName))).sorted()
    }

    private static func isSafeIconBaseName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 255 else { return false }
        return URL(fileURLWithPath: name).lastPathComponent == name
            && !name.contains("\\")
            && name != "."
            && name != ".."
    }

    private static func declaredIconCandidates(names: [String], bundleURL: URL) -> [URL] {
        names.flatMap { name in
            let path = name as NSString
            let base = path.pathExtension.lowercased() == "png"
                ? path.deletingPathExtension
                : name
            return [
                "\(base)@3x.png",
                "\(base)@2x.png",
                "\(base).png",
                "\(base)@3x~iphone.png",
                "\(base)@2x~iphone.png",
                "\(base)@3x~ipad.png",
                "\(base)@2x~ipad.png",
            ].map { bundleURL.appendingPathComponent($0, isDirectory: false) }
        }
    }

    private static func fallbackIconCandidates(bundleURL: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: bundleURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        .filter { candidate in
            let ext = candidate.pathExtension.lowercased()
            let name = candidate.lastPathComponent.lowercased()
            return ["png", "jpg", "jpeg", "webp"].contains(ext)
                && (name.contains("appicon") || name.contains("icon"))
                && candidate.deletingLastPathComponent().standardizedFileURL == bundleURL
        }
        .sorted { lhs, rhs in
            let left = iconScore(lhs.lastPathComponent)
            let right = iconScore(rhs.lastPathComponent)
            if left != right { return left > right }
            return lhs.lastPathComponent < rhs.lastPathComponent
        }
    }

    private static func iconScore(_ fileName: String) -> Int {
        let lower = fileName.lowercased()
        var score = lower.contains("appicon") || lower.contains("icon") ? 10 : 0
        if lower.contains("@3x") { score += 30 }
        if lower.contains("@2x") { score += 20 }
        if lower.contains("1024") { score += 15 }
        if lower.contains("76x76") { score += 8 }
        if lower.contains("60x60") { score += 6 }
        if lower.contains("40x40") || lower.contains("29x29") || lower.contains("20x20") {
            score -= 8
        }
        return score
    }

    private static func deduplicated(_ urls: [URL]) -> [URL] {
        var seen: Set<String> = []
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    private static func sourceRevision(
        bundleURL: URL,
        candidate: URL,
        fileSize: Int,
        modificationDate: Date?
    ) -> String {
        let source = [
            bundleURL.path,
            candidate.lastPathComponent,
            String(fileSize),
            String(modificationDate?.timeIntervalSince1970 ?? 0),
        ].joined(separator: "\u{0}")
        return SHA256.hash(data: Data(source.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func debugLog(
        event: String,
        applicationID: String,
        error: any Error
    ) {
        TrailLogger(.ios, "applications").debug(
            "\(event, privacy: .private)",
            ["app": .hash(applicationID), "error.type": .type(of: error)]
        )
    }

    private static func errorCode(for nativeError: String) -> TrailErrorCode {
        if nativeError.range(of: "not installed|no such application|does not exist", options: [.regularExpression, .caseInsensitive]) != nil {
            return .applicationNotInstalled
        }
        return .capabilityUnavailable
    }

    private static func clearDataContainer(_ suppliedURL: URL, deviceUDID: String) throws {
        let fileManager = FileManager.default
        let standardizedURL = suppliedURL.standardizedFileURL
        let containerURL = standardizedURL.resolvingSymlinksInPath().standardizedFileURL
        let expectedRoot = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices", isDirectory: true)
            .appendingPathComponent(deviceUDID, isDirectory: true)
            .appendingPathComponent("data/Containers/Data/Application", isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL
        let parent = containerURL.deletingLastPathComponent()
        let leaf = containerURL.lastPathComponent
        let range = NSRange(leaf.startIndex..<leaf.endIndex, in: leaf)
        guard standardizedURL == containerURL,
              parent == expectedRoot,
              containerUUID.firstMatch(in: leaf, range: range) != nil
        else {
            throw TrailError(
                code: .forbidden,
                message: "The Simulator data container failed its device-bound safety check."
            )
        }

        let preserved = Set([
            "Documents", "Library", "tmp", "SystemData",
            ".com.apple.mobile_container_manager.metadata.plist",
        ])
        for entry in try fileManager.contentsOfDirectory(atPath: containerURL.path) {
            let entryURL = containerURL.appendingPathComponent(entry)
            if preserved.contains(entry) {
                guard entry != ".com.apple.mobile_container_manager.metadata.plist" else { continue }
                if !fileManager.fileExists(atPath: entryURL.path) {
                    try fileManager.createDirectory(at: entryURL, withIntermediateDirectories: false)
                }
                let values = try entryURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else {
                    throw TrailError(
                        code: .forbidden,
                        message: "A preserved Simulator data root failed its directory safety check."
                    )
                }
                for child in try fileManager.contentsOfDirectory(atPath: entryURL.path) {
                    try fileManager.removeItem(at: entryURL.appendingPathComponent(child))
                }
            } else {
                try fileManager.removeItem(at: entryURL)
            }
        }
        for root in ["Documents", "Library", "tmp", "SystemData"] {
            let rootURL = containerURL.appendingPathComponent(root, isDirectory: true)
            if !fileManager.fileExists(atPath: rootURL.path) {
                try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: false)
            }
        }
    }
}
