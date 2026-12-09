import Foundation
import TrailRuntime

/// One piece of the Android setup: an SDK package Trail installs.
package enum AndroidSetupComponent: Sendable, Hashable {
    case platformTools
    case emulator
    case systemImage(apiLevel: Int)

    package var packagePath: String {
        switch self {
        case .platformTools: "platform-tools"
        case .emulator: "emulator"
        case let .systemImage(apiLevel): AndroidSetupDetector.systemImagePath(apiLevel: apiLevel)
        }
    }

    /// The license the package falls under when the manifest is not available to say so.
    var fallbackLicenseID: String {
        switch self {
        case .platformTools, .emulator: "android-sdk-license"
        case .systemImage: "android-sdk-arm-dbt-license"
        }
    }

    /// Extracted size over download size, in tenths. Measured in the runbook (§2): the manifest
    /// does not carry the extracted size.
    var extractedFactorTenths: Int64 {
        switch self {
        case .platformTools: 23
        case .emulator: 29
        case .systemImage: 23
        }
    }

    package init?(packagePath: String) {
        switch packagePath {
        case "platform-tools":
            self = .platformTools
        case "emulator":
            self = .emulator
        default:
            let parts = packagePath.split(separator: ";").map(String.init)
            guard parts.count == 4, parts[0] == "system-images", parts[1].hasPrefix("android-"),
                  let api = Int(parts[1].dropFirst("android-".count)),
                  parts[2] == AndroidSetupDetector.imageTag, parts[3] == AndroidSetupDetector.imageABI
            else { return nil }
            self = .systemImage(apiLevel: api)
        }
    }
}

extension AndroidRepositoryRevision {
    /// `35.4.9`, `36.1.9-rc1`: the first three numbers (a preview marker is dropped). Nil without digits.
    static func parse(_ text: String) -> AndroidRepositoryRevision? {
        let numbers = text.split(whereSeparator: { !$0.isNumber }).prefix(3).compactMap { Int($0) }
        guard let major = numbers.first else { return nil }
        return AndroidRepositoryRevision(
            major: major,
            minor: numbers.count > 1 ? numbers[1] : 0,
            micro: numbers.count > 2 ? numbers[2] : 0
        )
    }
}

/// The adb the host already has outside the target SDK, as the setup sees it.
package enum AndroidAdbPresence: Sendable, Equatable {
    /// No adb, or a loose one that does not run: setup downloads platform-tools.
    case none
    /// An adb in a real `platform-tools` folder (Homebrew cask, Google's zip, Android Studio).
    case revisioned(path: String, revision: String)
    /// A loose adb that runs (community build, manual copy): used as is, nothing downloaded.
    case loose(path: String)
}

/// Decides what the Android setup still has to do, from the SDK on disk, the repository manifest
/// and the AVD folder. Everything it reads is injected, so tests run on temp folders.
///
/// Reasons, in order: `tools_missing` (no `platform-tools` or `emulator`), `tools_outdated` (the
/// emulator is older than the system image requires), `runtime_missing` (the image), `device_missing`
/// (no usable AVD for the API). The plan holds only what is missing, in install order.
package struct AndroidSetupDetector: Sendable {
    package static let defaultAPILevel = 36
    package static let imageTag = "google_apis"
    package static let imageABI = "arm64-v8a"
    package static let profileID = "pixel_9"
    package static let profileName = "Pixel 9"
    /// Free space that must remain on top of the peak.
    package static let diskMarginBytes: Int64 = 2_000_000_000

    private let sdkRoot: @Sendable () -> URL?
    private let defaultSDKRoot: URL
    private let avdHome: URL
    private let manifest: @Sendable () async -> AndroidRepositoryManifest?
    private let runningEmulator: @Sendable () async -> String?
    private let freeDiskBytes: @Sendable (URL) -> Int64?
    private let licenseStore: AndroidLicenseStore
    private let host: AndroidRepositoryHost
    private let adb: @Sendable () async -> AndroidAdbPresence

    /// - Parameters:
    ///   - sdkRoot: the SDK the host resolves; nil when there is none (setup then targets `defaultSDKRoot`).
    ///   - manifest: the repository manifest, nil while unavailable (offline without a cached copy).
    ///   - runningEmulator: the id of an emulator that is running now, if any.
    ///   - freeDiskBytes: free bytes on the volume of the given folder (or its nearest existing parent).
    ///   - adb: the adb the host resolves outside the SDK; platform-tools is downloaded only when this is `.none`
    ///     and the SDK has none.
    package init(
        sdkRoot: @escaping @Sendable () -> URL?,
        defaultSDKRoot: URL,
        avdHome: URL,
        manifest: @escaping @Sendable () async -> AndroidRepositoryManifest?,
        runningEmulator: @escaping @Sendable () async -> String? = { nil },
        freeDiskBytes: @escaping @Sendable (URL) -> Int64? = AndroidSetupDetector.systemFreeDiskBytes,
        licenseStore: AndroidLicenseStore = AndroidLicenseStore(),
        host: AndroidRepositoryHost = .appleSilicon,
        adb: @escaping @Sendable () async -> AndroidAdbPresence = { .none }
    ) {
        self.sdkRoot = sdkRoot
        self.defaultSDKRoot = defaultSDKRoot
        self.avdHome = avdHome
        self.manifest = manifest
        self.runningEmulator = runningEmulator
        self.freeDiskBytes = freeDiskBytes
        self.licenseStore = licenseStore
        self.host = host
        self.adb = adb
    }

    /// The folder setup installs into: the resolved SDK, else the default location.
    package func targetSDKRoot() -> URL {
        sdkRoot() ?? defaultSDKRoot
    }

    /// Free bytes on the volume of the SDK setup installs into.
    package func freeDiskBytesOnTargetVolume() -> Int64? {
        freeDiskBytes(targetSDKRoot())
    }

    package static func systemImagePath(apiLevel: Int) -> String {
        "system-images;android-\(apiLevel);\(imageTag);\(imageABI)"
    }

    /// `Android 16` for API 36; nil for an API this table does not know.
    package static func marketingVersion(apiLevel: Int) -> String? {
        let table = [
            36: "16", 35: "15", 34: "14", 33: "13", 32: "12L", 31: "12", 30: "11", 29: "10", 28: "9", 27: "8.1",
            26: "8.0",
        ]
        return table[apiLevel]
    }

    // MARK: - Detection

    /// One more device of `model`, whatever the platform's state: the plan holds what the system
    /// still needs and always the `createDevice` step.
    package struct AddDevice: Sendable, Equatable {
        package var model: AndroidDeviceModel
        /// The name asked for; nil names the device after the model.
        package var name: String?

        package init(model: AndroidDeviceModel, name: String? = nil) {
            self.model = model
            self.name = name
        }
    }

    /// The oldest API level the catalog offers.
    package static let minimumCatalogAPILevel = 26

    package func detect(
        apiLevel: Int = AndroidSetupDetector.defaultAPILevel,
        adding: AddDevice? = nil,
        adbOnly: Bool = false
    ) async -> PlatformSetupEntry {
        let sdk = targetSDKRoot()
        let fileManager = FileManager.default
        func exists(_ relative: String) -> Bool {
            fileManager.fileExists(atPath: sdk.appendingPathComponent(relative).path)
        }

        let sdkHasTools = exists("platform-tools/source.properties") || exists("platform-tools/adb")
        // Only Trail's own SDK adb is looked up when the SDK has none: one adb in use, never a second download.
        let hostAdb: AndroidAdbPresence = sdkHasTools ? .none : await adb()
        let toolsInstalled = sdkHasTools || hostAdb != .none
        let emulatorInstalled = exists("emulator/source.properties") || exists("emulator/emulator")
        let imageFolder = "system-images/android-\(apiLevel)/\(Self.imageTag)/\(Self.imageABI)"
        let imageInstalled = exists("\(imageFolder)/source.properties") || exists("\(imageFolder)/system.img")

        let manifest = await manifest()
        var toolsRevision = revision(at: sdk.appendingPathComponent("platform-tools/source.properties"))
        if toolsRevision == nil, case let .revisioned(_, hostRevision) = hostAdb { toolsRevision = hostRevision }
        let emulatorRevision = revision(at: sdk.appendingPathComponent("emulator/source.properties"))

        let imageComponent = AndroidSetupComponent.systemImage(apiLevel: apiLevel)
        let minEmulator = minimumEmulator(
            imageSourceProperties: sdk.appendingPathComponent("\(imageFolder)/source.properties"),
            imagePackage: manifest?.latest(path: imageComponent.packagePath, host: host)
        )
        let emulatorOutdated: Bool
        if emulatorInstalled, let minEmulator, let current = emulatorRevision.flatMap(AndroidRepositoryRevision.parse) {
            emulatorOutdated = current < minEmulator
        } else {
            emulatorOutdated = false
        }

        let avd = adding == nil ? usableAVD(apiLevel: apiLevel, sdk: sdk) : nil

        // What the plan installs, in order.
        var components: [AndroidSetupComponent] = []
        if !toolsInstalled { components.append(.platformTools) }
        if !emulatorInstalled || emulatorOutdated { components.append(.emulator) }
        if !imageInstalled { components.append(imageComponent) }

        var emulatorInUse: String?
        if emulatorOutdated { emulatorInUse = await runningEmulator() }

        // `adbOnly`: the plan is platform-tools alone (no emulator, image or device); the entry's
        // status and reason keep describing the whole platform.
        if adbOnly { components = components.filter { $0 == .platformTools } }
        var plan = planSteps(
            components: components, manifest: manifest, sdk: sdk, emulatorInUse: adbOnly ? nil : emulatorInUse)
        if avd == nil, !adbOnly { plan.append(PlatformSetupStep(kind: .createDevice)) }

        let reason: PlatformSetupReason?
        if !toolsInstalled || !emulatorInstalled {
            reason = .toolsMissing
        } else if emulatorOutdated {
            reason = .toolsOutdated
        } else if !imageInstalled {
            reason = .runtimeMissing
        } else if avd == nil {
            reason = .deviceMissing
        } else {
            reason = nil
        }

        // Where the adb in use is: the SDK's own, else the host's (Homebrew's, a loose one), else none.
        let adbPath: String?
        if sdkHasTools {
            adbPath = sdk.appendingPathComponent("platform-tools/adb").path
        } else {
            switch hostAdb {
            case let .revisioned(path, _), let .loose(path): adbPath = path
            case .none: adbPath = nil
            }
        }
        let componentFacts = [
            PlatformComponentFact(
                id: "platform-tools",
                installed: toolsInstalled,
                version: toolsRevision,
                path: toolsInstalled ? adbPath : nil
            ),
            PlatformComponentFact(
                id: "emulator",
                installed: emulatorInstalled,
                version: emulatorRevision,
                path: emulatorInstalled ? sdk.appendingPathComponent("emulator/emulator").path : nil
            ),
        ]

        return PlatformSetupEntry(
            platform: .android,
            status: reason == nil ? .ready : .needsAction,
            reason: reason,
            toolchain: PlatformToolchainFact(
                name: "Android SDK",
                version: emulatorRevision ?? toolsRevision ?? "",
                path: sdk.path
            ),
            system: PlatformSystemFact(
                name: "Android",
                version: Self.marketingVersion(apiLevel: apiLevel) ?? "API \(apiLevel)",
                build: String(apiLevel),
                installed: imageInstalled
            ),
            device: avd.map { PlatformDeviceFact(name: $0.name, modelID: $0.profile, exists: true) }
                ?? plannedDevice(adding),
            plan: plan,
            licenses: pendingLicenses(components: components, manifest: manifest, sdk: sdk),
            catalog: catalog(manifest: manifest, sdk: sdk),
            components: componentFacts
        )
    }

    /// The device a plan would create: the default Pixel 9, or the requested model under the name
    /// the AVD writer will give it (made unique among the AVDs there).
    private func plannedDevice(_ adding: AddDevice?) -> PlatformDeviceFact {
        guard let adding else {
            return PlatformDeviceFact(name: Self.profileName, modelID: Self.profileID, exists: false)
        }
        let requested = adding.name ?? adding.model.name
        let unique = AndroidAVDWriter(avdHome: avdHome).availableName(
            name: AndroidDeviceModels.avdIdentifier(from: requested), displayName: requested)
        return PlatformDeviceFact(name: unique.displayName, modelID: adding.model.id, exists: false)
    }

    // MARK: - Catalog

    /// The models Trail frames and the `google_apis` arm64 systems of API 26 and up: those the
    /// manifest lists and those already in the SDK, newest first.
    private func catalog(manifest: AndroidRepositoryManifest?, sdk: URL) -> PlatformSetupCatalog {
        let prefix = "system-images;android-"
        let suffix = ";\(Self.imageTag);\(Self.imageABI)"
        var levels = Set<Int>()
        for package in manifest?.packages ?? [] where package.path.hasPrefix(prefix) && package.path.hasSuffix(suffix) {
            let middle = package.path.dropFirst(prefix.count).dropLast(suffix.count)
            if let level = Int(middle) { levels.insert(level) }
        }
        let imagesRoot = sdk.appendingPathComponent("system-images", isDirectory: true)
        var imageFolders: [String] = []
        if FileManager.default.fileExists(atPath: imagesRoot.path) {
            do {
                imageFolders = try FileManager.default.contentsOfDirectory(atPath: imagesRoot.path)
            } catch {
                AndroidSetupLog.detector.debug(
                    "System images folder unreadable",
                    ["path": .private(imagesRoot.path), "error": .error(error)])
            }
        }
        for name in imageFolders where name.hasPrefix("android-") {
            if let level = Int(name.dropFirst("android-".count)) { levels.insert(level) }
        }
        let systems = levels.filter { $0 >= Self.minimumCatalogAPILevel }.sorted(by: >).map { level in
            let folder = "system-images/android-\(level)/\(Self.imageTag)/\(Self.imageABI)"
            let installed = [
                "\(folder)/source.properties", "\(folder)/system.img",
            ].contains { FileManager.default.fileExists(atPath: sdk.appendingPathComponent($0).path) }
            let size = manifest?.latest(path: Self.systemImagePath(apiLevel: level), host: host)?
                .archive(os: host.os, arch: host.arch)?.sizeBytes
            return PlatformSetupSystem(
                version: Self.marketingVersion(apiLevel: level) ?? "API \(level)",
                build: String(level),
                installed: installed,
                downloadBytes: installed ? nil : size
            )
        }
        return PlatformSetupCatalog(models: AndroidDeviceModels.catalogModels, systems: systems)
    }

    // MARK: - Plan

    private func planSteps(
        components: [AndroidSetupComponent],
        manifest: AndroidRepositoryManifest?,
        sdk: URL,
        emulatorInUse: String?
    ) -> [PlatformSetupStep] {
        let free = freeDiskBytes(sdk)
        var extractedSoFar: Int64 = 0
        var steps: [PlatformSetupStep] = []
        for component in components {
            let archive = manifest?.latest(path: component.packagePath, host: host)?
                .archive(os: host.os, arch: host.arch)
            var peak: Int64?
            if let size = archive?.sizeBytes {
                let extracted = size * component.extractedFactorTenths / 10
                peak = extractedSoFar + size + extracted + Self.diskMarginBytes
                extractedSoFar += extracted
            }
            var block: PlatformSetupBlock?
            if component == .emulator, let running = emulatorInUse {
                block = .deviceInUse(deviceID: running)
            } else if let peak, let free, free < peak {
                block = .insufficientDisk(needBytes: peak, freeBytes: free)
            }
            for kind in [PlatformSetupStepKind.download, .install] {
                steps.append(
                    PlatformSetupStep(
                        kind: kind,
                        downloadBytes: kind == .download ? archive?.sizeBytes : nil,
                        peakDiskBytes: peak,
                        blockedBy: block,
                        component: component.packagePath
                    )
                )
            }
        }
        return steps
    }

    /// The licenses the planned packages fall under that are not accepted yet, first use first.
    private func pendingLicenses(
        components: [AndroidSetupComponent],
        manifest: AndroidRepositoryManifest?,
        sdk: URL
    ) -> [PlatformSetupLicense] {
        var ids: [String] = []
        for component in components {
            let declared = manifest?.latest(path: component.packagePath, host: host)?.licenseID
            let id = declared ?? component.fallbackLicenseID
            if !ids.contains(id) { ids.append(id) }
        }
        return ids.filter { !licenseStore.isAccepted($0, sdkRoot: sdk) }
            .map { PlatformSetupLicense(id: $0, accepted: false) }
    }

    // MARK: - Reading the SDK

    private func revision(at sourceProperties: URL) -> String? {
        guard FileManager.default.fileExists(atPath: sourceProperties.path) else { return nil }
        do {
            return try AndroidSourceProperties.read(at: sourceProperties).revision
        } catch {
            AndroidSetupLog.detector.debug(
                "Package revision unreadable",
                ["path": .private(sourceProperties.path), "error": .error(error)])
            return nil
        }
    }

    /// The emulator the image needs: the installed image's `Pkg.Dependencies`, else the manifest's.
    private func minimumEmulator(
        imageSourceProperties: URL,
        imagePackage: AndroidRepositoryPackage?
    ) -> AndroidRepositoryRevision? {
        if FileManager.default.fileExists(atPath: imageSourceProperties.path) {
            do {
                let properties = try AndroidSourceProperties.read(at: imageSourceProperties)
                if let required = properties.dependencies.first(where: { $0.path == "emulator" }),
                   let text = required.revision, let parsed = AndroidRepositoryRevision.parse(text) {
                    return parsed
                }
            } catch {
                AndroidSetupLog.detector.debug(
                    "Image dependencies unreadable",
                    ["path": .private(imageSourceProperties.path), "error": .error(error)])
            }
        }
        return imagePackage?.dependencies.first(where: { $0.path == "emulator" })?.minRevision
    }

    /// An AVD with its `.ini`, its `config.ini` and the image folder `image.sysdir.1` names, on `apiLevel`.
    private func usableAVD(apiLevel: Int, sdk: URL) -> (name: String, profile: String?)? {
        let fileManager = FileManager.default
        let entries: [String]
        do {
            guard fileManager.fileExists(atPath: avdHome.path) else { return nil }
            entries = try fileManager.contentsOfDirectory(atPath: avdHome.path).sorted()
        } catch {
            AndroidSetupLog.detector.debug(
                "AVD folder unreadable",
                ["path": .private(avdHome.path), "error": .error(error)])
            return nil
        }
        for entry in entries where entry.hasSuffix(".ini") {
            let name = String(entry.dropLast(".ini".count))
            let folder = AndroidAVDInstallation.avdFolder(avdName: name, in: avdHome)
            let config = folder.appendingPathComponent("config.ini")
            guard let text = try? String(contentsOf: config, encoding: .utf8) else {
                AndroidSetupLog.detector.debug(
                    "AVD skipped (no config.ini)", ["name": .private(name)])
                continue
            }
            let values = AndroidSourceProperties(parsing: text).values
            guard let sysdir = values["image.sysdir.1"], !sysdir.isEmpty else {
                AndroidSetupLog.detector.debug(
                    "AVD skipped (no image.sysdir.1)", ["name": .private(name)])
                continue
            }
            let imageURL = sysdir.hasPrefix("/")
                ? URL(fileURLWithPath: sysdir, isDirectory: true)
                : sdk.appendingPathComponent(sysdir, isDirectory: true)
            guard fileManager.fileExists(atPath: imageURL.path) else {
                AndroidSetupLog.detector.debug(
                    "AVD skipped (image folder missing)", ["name": .private(name)])
                continue
            }
            guard imageURL.pathComponents.contains("android-\(apiLevel)") else { continue }
            return (name, values["hw.device.name"])
        }
        return nil
    }

    // MARK: - Disk

    /// `volumeAvailableCapacityForImportantUsage` of the volume `url` lives on (its nearest existing parent).
    package static let systemFreeDiskBytes: @Sendable (URL) -> Int64? = { url in
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }
        do {
            return try probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
        } catch {
            AndroidSetupLog.detector.debug(
                "Free disk space unreadable", ["error": .error(error)])
            return nil
        }
    }
}

/// Debug logs of the setup's detection, provider and watcher. Paths are private.
enum AndroidSetupLog {
    static let detector = TrailLogger(.android, "setup.detector")
    static let provider = TrailLogger(.android, "setup.provider")
    static let watcher = TrailLogger(.android, "setup.watcher")
}
