import Foundation
import TrailAndroidShared
import TrailRuntime

/// Read-only, session-adjacent resolution of the physical shell used by an Android AVD.
///
/// The resolver intentionally owns no Runner, ADB, gRPC, or stream resource. The AVD skin is
/// host metadata, so resolving it stays finite and independent from the H.264 media queue.
protocol AndroidDeviceFrameResolving: Sendable {
    func resolveDeviceFrame(
        forAVDName avdName: String,
        screenGeometry: ScreenGeometry
    ) async -> PlatformDeviceFrame?

    /// The AVD's configured portrait panel (`hw.lcd.*`), readable while the emulator is stopped.
    func naturalScreenGeometry(forAVDName avdName: String) async -> ScreenGeometry?

    /// Drops what was resolved for the AVD, after its `config.ini` was rewritten.
    func invalidateDeviceFrame(forAVDName avdName: String) async
}

extension AndroidDeviceFrameResolving {
    func naturalScreenGeometry(forAVDName _: String) async -> ScreenGeometry? { nil }
    func invalidateDeviceFrame(forAVDName _: String) async {}
}

/// Minimal async filesystem seam. It keeps the parser/geometry tests hermetic and makes the
/// production resolver strictly read-only.
protocol AndroidDeviceFrameFileSystem: Sendable {
    func readFile(at url: URL, maximumBytes: Int) async throws -> Data
}

struct LocalAndroidDeviceFrameFileSystem: AndroidDeviceFrameFileSystem {
    func readFile(at url: URL, maximumBytes: Int) async throws -> Data {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true else {
            throw AndroidDeviceFrameResolutionError.notARegularFile
        }
        if let byteCount = values.fileSize, byteCount > maximumBytes {
            throw AndroidDeviceFrameResolutionError.fileTooLarge(
                actualBytes: byteCount,
                maximumBytes: maximumBytes
            )
        }
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        guard data.count <= maximumBytes else {
            throw AndroidDeviceFrameResolutionError.fileTooLarge(
                actualBytes: data.count,
                maximumBytes: maximumBytes
            )
        }
        return data
    }
}

/// Resolves the standard Android Emulator AVD skin declaration:
/// `<avd>.avd/config.ini` → `skin.path` → `layout` + artwork for the current orientation.
///
/// Successful skins are memoized by AVD name. The cached value deliberately excludes the live
/// `ScreenGeometry`; every response is rebuilt with geometry read from the current authenticated
/// Runner connection so a stale stream epoch cannot be reported as current frame metadata.
actor AndroidAVDDeviceFrameResolver: AndroidDeviceFrameResolving {
    private static let maximumManifestBytes = 1 * 1_024 * 1_024

    typealias DebugLog = @Sendable (_ event: String, _ context: [String: String]) -> Void

    private let avdDirectory: URL
    /// SDK roots a relative `skin.path` resolves against, as the Emulator does.
    private let sdkRoots: [URL]
    private let fileSystem: any AndroidDeviceFrameFileSystem
    /// Android Studio's art downloaded on demand when the hardware profile's skin is not on this
    /// Mac (`AndroidDeviceArtStore`); nil = local skins only.
    private let artStore: AndroidDeviceArtStore?
    private let debugLog: DebugLog
    private var cachedSkins: [AndroidAVDSkinCacheKey: AndroidResolvedAVDSkin] = [:]
    private var pendingSkins: [AndroidAVDSkinCacheKey: Task<AndroidResolvedAVDSkin?, Never>] = [:]
    /// Bumped by `invalidateDeviceFrame`; a resolution started under an older count is not cached.
    private var invalidations: [String: Int] = [:]

    init(
        avdDirectory: URL? = nil,
        sdkRoots: [URL]? = nil,
        fileSystem: any AndroidDeviceFrameFileSystem = LocalAndroidDeviceFrameFileSystem(),
        artStore: AndroidDeviceArtStore? = nil,
        debugLog: DebugLog? = nil
    ) {
        self.avdDirectory = (avdDirectory ?? Self.defaultAVDDirectory()).standardizedFileURL
        self.sdkRoots = (sdkRoots ?? Self.defaultSDKRoots()).map(\.standardizedFileURL)
        self.fileSystem = fileSystem
        self.artStore = artStore
        self.debugLog = debugLog ?? Self.defaultDebugLog
    }

    /// `ANDROID_HOME`, `ANDROID_SDK_ROOT`, then the SDK the Dock app finds without either.
    static func defaultSDKRoots(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        var roots: [URL] = []
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let value = environment[key], !value.isEmpty {
                roots.append(URL(fileURLWithPath: value, isDirectory: true))
            }
        }
        roots.append(
            homeDirectory
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Android", isDirectory: true)
                .appendingPathComponent("sdk", isDirectory: true)
        )
        var seen = Set<String>()
        return roots.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// The AVD's folder as `<avdDirectory>/<name>.ini` declares it (`path=`, else `path.rel=`
    /// against the directory above `avd/`), the way the Emulator finds it: `avdmanager create avd
    /// -p` and moved AVDs live outside `<avdDirectory>/<name>.avd`, which is the fallback. A
    /// declared folder counts only when its `config.ini` is there: an `.ini` restored from another
    /// Mac or account keeps a stale absolute `path=`, and the Emulator then tries the next one too.
    static func avdFolder(named name: String, in avdDirectory: URL) -> URL {
        let fallback = avdDirectory.appendingPathComponent("\(name).avd", isDirectory: true).standardizedFileURL
        let iniURL = avdDirectory.appendingPathComponent("\(name).ini", isDirectory: false)
        guard FileManager.default.fileExists(atPath: iniURL.path) else { return fallback }
        do {
            let declared = folders(declaredBy: try AndroidAVDConfig.parse(Data(contentsOf: iniURL)), avdDirectory: avdDirectory)
            return declared.first { hasReadableConfig(in: $0) } ?? fallback
        } catch {
            AndroidLog.deviceFrame.debug("AVD ini unreadable; using <name>.avd \(error: error)")
            return fallback
        }
    }

    /// The same through the read-only file seam, for the resolver.
    static func avdFolder(
        named name: String,
        in avdDirectory: URL,
        fileSystem: any AndroidDeviceFrameFileSystem
    ) async -> URL {
        let fallback = avdDirectory.appendingPathComponent("\(name).avd", isDirectory: true).standardizedFileURL
        let iniURL = avdDirectory.appendingPathComponent("\(name).ini", isDirectory: false)
        do {
            let config = try AndroidAVDConfig.parse(
                await fileSystem.readFile(at: iniURL, maximumBytes: maximumManifestBytes)
            )
            for candidate in folders(declaredBy: config, avdDirectory: avdDirectory) {
                do {
                    _ = try await fileSystem.readFile(
                        at: candidate.appendingPathComponent("config.ini", isDirectory: false),
                        maximumBytes: maximumManifestBytes
                    )
                    return candidate
                } catch {
                    AndroidLog.deviceFrame.debug(
                        "Declared AVD folder has no readable config.ini; trying the next \(error: error)"
                    )
                }
            }
            return fallback
        } catch {
            // Usual for an AVD without its `.ini` beside it (tests, hand-made AVDs).
            AndroidLog.deviceFrame.debug("AVD ini unreadable; using <name>.avd \(error: error)")
            return fallback
        }
    }

    /// The same test as the resolver's file seam: a regular, readable `config.ini` within
    /// `maximumManifestBytes`, so the repair and the mirror always pick the same folder.
    private static func hasReadableConfig(in folder: URL) -> Bool {
        let config = folder.appendingPathComponent("config.ini", isDirectory: false)
        do {
            let values = try config.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            return values.isRegularFile == true
                && (values.fileSize ?? 0) <= maximumManifestBytes
                && FileManager.default.isReadableFile(atPath: config.path)
        } catch {
            AndroidLog.deviceFrame.debug("Declared AVD folder has no config.ini \(error: error)")
            return false
        }
    }

    /// `path=` then `path.rel=`, in the Emulator's order; existence is the caller's to check.
    private static func folders(declaredBy ini: AndroidAVDConfig, avdDirectory: URL) -> [URL] {
        var folders: [URL] = []
        if let path = ini.value(for: "path"), path.hasPrefix("/") {
            folders.append(URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL)
        }
        if let relative = ini.value(for: "path.rel"), !relative.isEmpty, !relative.hasPrefix("/") {
            folders.append(
                avdDirectory.deletingLastPathComponent()
                    .appendingPathComponent(relative, isDirectory: true)
                    .standardizedFileURL
            )
        }
        return folders
    }

    static func defaultAVDDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let explicit = environment["ANDROID_AVD_HOME"], !explicit.isEmpty {
            return URL(fileURLWithPath: explicit, isDirectory: true)
        }
        if let sdkHome = environment["ANDROID_SDK_HOME"], !sdkHome.isEmpty {
            return URL(fileURLWithPath: sdkHome, isDirectory: true)
                .appendingPathComponent(".android", isDirectory: true)
                .appendingPathComponent("avd", isDirectory: true)
        }
        return homeDirectory
            .appendingPathComponent(".android", isDirectory: true)
            .appendingPathComponent("avd", isDirectory: true)
    }

    func resolveDeviceFrame(
        forAVDName avdName: String,
        screenGeometry: ScreenGeometry
    ) async -> PlatformDeviceFrame? {
        guard !Task.isCancelled else { return nil }
        guard screenGeometry.orientation == .portrait || screenGeometry.orientation == .landscape else {
            debugLog(
                "android_device_frame_geometry_unavailable",
                ["avd": avdName, "reason": "unknown_screen_orientation" ]
            )
            return nil
        }
        guard let skin = await skin(
            forAVDName: avdName,
            orientation: screenGeometry.orientation,
            posture: screenGeometry.posture
        ) else { return nil }
        do {
            return try skin.makeFrame(screenGeometry: screenGeometry)
        } catch {
            debugLog(
                "android_device_frame_geometry_unavailable",
                [
                    "avd": avdName,
                    "causeType": String(reflecting: type(of: error)),
                ]
            )
            return nil
        }
    }

    /// The posture a foldable AVD boots in: its hinge's default angle against its posture
    /// definitions' closed range (`0-30` on the Pixel folds); nil for an AVD without a hinge.
    static func defaultPosture(_ config: AndroidAVDConfig) -> DevicePosture? {
        guard config.value(for: "hw.sensor.hinge")?.lowercased() == "yes" else { return nil }
        let angle = config.value(for: "hw.sensor.hinge.defaults")
            .flatMap { Double($0.split(separator: ",").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? "") }
            ?? 180
        let closedUpperBound = config.value(for: "hw.sensor.hinge_angles_posture_definitions")
            .flatMap { $0.split(separator: ",").first }
            .flatMap { $0.split(separator: "-").last }
            .flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            ?? 30
        return angle <= closedUpperBound ? .folded : .unfolded
    }

    func naturalScreenGeometry(forAVDName avdName: String) async -> ScreenGeometry? {
        guard Self.isSafeAVDName(avdName) else { return nil }
        let configURL = await Self.avdFolder(named: avdName, in: avdDirectory, fileSystem: fileSystem)
            .appendingPathComponent("config.ini", isDirectory: false)
        do {
            let config = try AndroidAVDConfig.parse(
                await fileSystem.readFile(at: configURL, maximumBytes: Self.maximumManifestBytes)
            )
            guard let width = config.value(for: "hw.lcd.width").flatMap(Int.init),
                  let height = config.value(for: "hw.lcd.height").flatMap(Int.init),
                  let density = config.value(for: "hw.lcd.density").flatMap(Double.init),
                  width > 0, height > 0, density > 0
            else {
                debugLog("android_device_frame_geometry_unavailable", ["avd": avdName, "reason": "missing_lcd"])
                return nil
            }
            // Android's baseline density is 160 dpi.
            let scale = density / 160
            // A foldable has no posture while stopped: it shows the one it boots in, the AVD's own
            // `hw.sensor.hinge.defaults` (180, open, on every Pixel fold), so a stopped fold keeps
            // its frame instead of none. Open is the inner panel (`hw.lcd`, as the Emulator lays
            // it out), folded the cover (`hw.displayRegion.0.1`).
            if let posture = Self.defaultPosture(config) {
                let size: (Int, Int)
                if posture == .folded,
                   let coverWidth = config.value(for: "hw.displayRegion.0.1.width").flatMap(Int.init),
                   let coverHeight = config.value(for: "hw.displayRegion.0.1.height").flatMap(Int.init),
                   coverWidth > 0, coverHeight > 0 {
                    size = (coverWidth, coverHeight)
                } else {
                    size = (width, height)
                }
                let pixelSize = try ScreenPixelSize(width: size.0, height: size.1)
                return try ScreenGeometry(
                    viewportInScreenPoints: ScreenRect(
                        x: 0,
                        y: 0,
                        width: Double(size.0) / scale,
                        height: Double(size.1) / scale
                    ),
                    pixelSize: pixelSize,
                    scale: scale,
                    display: ScreenDisplay(
                        identifier: 0,
                        panelCount: 2,
                        posture: posture,
                        nativePixelSize: pixelSize,
                        contentRotation: 0
                    )
                )
            }
            // `hw.lcd` is the panel in its natural orientation, as the Emulator lays it out: a
            // phone's is portrait (1080×2400), a tablet's landscape (Pixel Tablet 2560×1600, whose
            // skin declares only a landscape layout).
            let pixelWidth = width
            let pixelHeight = height
            return try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(
                    x: 0,
                    y: 0,
                    width: Double(pixelWidth) / scale,
                    height: Double(pixelHeight) / scale
                ),
                pixelSize: ScreenPixelSize(width: pixelWidth, height: pixelHeight),
                scale: scale
            )
        } catch {
            debugLog(
                "android_device_frame_geometry_unavailable",
                ["avd": avdName, "causeType": String(reflecting: type(of: error))]
            )
            return nil
        }
    }

    func invalidateDeviceFrame(forAVDName avdName: String) {
        cachedSkins = cachedSkins.filter { $0.key.avdName != avdName }
        // A resolution already running read the files before the change: it must neither be
        // joined by a new request nor cache its result.
        pendingSkins = pendingSkins.filter { $0.key.avdName != avdName }
        invalidations[avdName, default: 0] += 1
    }

    private func skin(
        forAVDName avdName: String,
        orientation: ScreenOrientation,
        posture: DevicePosture?
    ) async -> AndroidResolvedAVDSkin? {
        let key = AndroidAVDSkinCacheKey(avdName: avdName, orientation: orientation, posture: posture)
        if let cached = cachedSkins[key] { return cached }
        if let pending = pendingSkins[key] {
            return await pending.value
        }

        // The task captures only immutable, Sendable inputs. It keeps the actor available while
        // bounded filesystem reads suspend and coalesces concurrent frame requests for one AVD.
        let avdDirectory = self.avdDirectory
        let sdkRoots = self.sdkRoots
        let fileSystem = self.fileSystem
        let artStore = self.artStore
        let debugLog = self.debugLog
        let task = Task { [avdDirectory, sdkRoots, fileSystem, artStore, debugLog] in
            await Self.loadSkin(
                avdName: avdName,
                orientation: orientation,
                posture: posture,
                avdDirectory: avdDirectory,
                sdkRoots: sdkRoots,
                fileSystem: fileSystem,
                artStore: artStore,
                debugLog: debugLog
            )
        }
        let invalidation = invalidations[avdName, default: 0]
        pendingSkins[key] = task
        let resolved = await task.value
        guard invalidation == invalidations[avdName, default: 0] else {
            debugLog("android_device_frame_resolution_superseded", ["avd": avdName])
            return resolved
        }
        pendingSkins.removeValue(forKey: key)
        if let resolved {
            cachedSkins[key] = resolved
        }
        return resolved
    }

    private static func loadSkin(
        avdName: String,
        orientation: ScreenOrientation,
        posture: DevicePosture?,
        avdDirectory: URL,
        sdkRoots: [URL],
        fileSystem: any AndroidDeviceFrameFileSystem,
        artStore: AndroidDeviceArtStore?,
        debugLog: @escaping DebugLog
    ) async -> AndroidResolvedAVDSkin? {
        guard isSafeAVDName(avdName) else {
            debugLog("android_device_frame_unavailable", ["avd": avdName, "reason": "invalid_avd_name"])
            return nil
        }

        do {
            let avdRoot = await avdFolder(named: avdName, in: avdDirectory, fileSystem: fileSystem)
            let configURL = avdRoot.appendingPathComponent("config.ini", isDirectory: false)
            let configData = try await fileSystem.readFile(
                at: configURL,
                maximumBytes: maximumManifestBytes
            )
            let config = try AndroidAVDConfig.parse(configData)
            var candidates = try skinCandidates(config: config, avdRoot: avdRoot, sdkRoots: sdkRoots)
            if let artStore, let model = hardwareModel(in: config), artStore.manifest.skinFiles(for: model) != nil {
                // No local skin has a layout: the profile's art comes from AOSP, once, then from
                // Trail's data folder. Never awaited here (this may run inside a Session lease and
                // the network may be slow or gone): this answer has no shell, and the art's arrival
                // is pushed (`deviceArt` topic) so the client resolves again.
                if artStore.downloadedDirectory(for: model) == nil,
                   await !hasLayout(in: candidates, fileSystem: fileSystem, debugLog: debugLog) {
                    artStore.prefetch(model)
                    debugLog("android_device_frame_art_downloading", ["avd": avdName, "model": model])
                }
                candidates.append(artStore.directory(for: model))
            }
            let (skinDirectory, layoutData, selection) = try await readSkinLayout(
                config.value(for: "skin.path") ?? "",
                candidates: candidates,
                orientation: orientation,
                posture: posture,
                fileSystem: fileSystem,
                debugLog: debugLog
            )
            let layout = try AndroidAVDSkinLayout.parse(layoutData)
            let plan = try layout.plan(selection: selection)

            let backgroundURL = try assetURL(
                named: plan.backgroundImageName,
                in: skinDirectory
            )
            let backgroundData = try await fileSystem.readFile(
                at: backgroundURL,
                maximumBytes: DeviceFrameLimits.maximumAssetBytes
            )
            let backgroundSize = try AndroidFrameImageMetadata.pixelSize(in: backgroundData)
            let backgroundLayer = try DeviceFrameLayer(
                role: .shellUnderlay,
                pixelSize: backgroundSize,
                destinationRect: try plan.backgroundDestination(for: backgroundSize),
                contentType: try AndroidFrameImageMetadata.contentType(in: backgroundData),
                data: backgroundData
            )

            var layers = [backgroundLayer]
            var sourceBytes = Data()
            sourceBytes.append(configData)
            sourceBytes.append(layoutData)
            sourceBytes.append(backgroundData)

            if let maskImageName = plan.maskImageName {
                let maskURL = try assetURL(named: maskImageName, in: skinDirectory)
                let maskData = try await fileSystem.readFile(
                    at: maskURL,
                    maximumBytes: DeviceFrameLimits.maximumAssetBytes
                )
                let maskSize = try AndroidFrameImageMetadata.pixelSize(in: maskData)
                let maskLayer = try DeviceFrameLayer(
                    role: .displayMask,
                    maskPolarity: .occludedAlpha,
                    pixelSize: maskSize,
                    destinationRect: try plan.maskDestination(for: maskSize),
                    contentType: try AndroidFrameImageMetadata.contentType(in: maskData),
                    data: maskData
                )
                layers.append(maskLayer)
                sourceBytes.append(maskData)
            }

            return AndroidResolvedAVDSkin(
                frameSize: plan.frameSize,
                displayRect: plan.displayRect,
                cornerRadii: plan.cornerRadii,
                sourceRevision: "android-avd-skin-\(AndroidRunnerArtifactDigest.hexDigest(of: sourceBytes))",
                layers: layers
            )
        } catch {
            debugLog(
                "android_device_frame_unavailable",
                [
                    "avd": avdName,
                    "causeType": String(reflecting: type(of: error)),
                ]
            )
            return nil
        }
    }

    static func isSafeAVDName(_ value: String) -> Bool {
        !value.isEmpty
            && !value.contains("..")
            && !value.contains("/")
            && !value.contains("\\")
            && !value.unicodeScalars.contains(where: { $0.value == 0 })
    }

    /// The skin folders Trail tries for an AVD, in order: the declared `skin.path` where the
    /// Emulator looks for it, then the SDK's skin for the AVD's hardware profile
    /// (`<sdk>/skins/<hw.device.name>`). `avdmanager create avd -d pixel_8` writes no skin lines,
    /// and a declared skin may be gone from this Mac; the profile's skin is the same art Android
    /// Studio would have declared, so Trail shows the frame without touching `config.ini`. A skin
    /// turned off on purpose (`_no_skin`, `WxH`) has no candidates: Trail leaves it off.
    static func skinCandidates(config: AndroidAVDConfig, avdRoot: URL, sdkRoots: [URL]) throws -> [URL] {
        let declared = config.value(for: "skin.path")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let declared, !declared.isEmpty, AndroidAVDSkinInspector.isDeliberatelyFrameless(declared) {
            throw AndroidDeviceFrameResolutionError.missingSkinPath
        }
        var candidates: [URL] = []
        if let declared, !declared.isEmpty {
            candidates += try skinDirectoryCandidates(declared, avdRoot: avdRoot, sdkRoots: sdkRoots)
        }
        candidates += hardwareProfileSkinCandidates(config: config, sdkRoots: sdkRoots)
            .filter { !candidates.contains($0) }
        guard !candidates.isEmpty else { throw AndroidDeviceFrameResolutionError.missingSkinPath }
        return candidates
    }

    /// Whether any candidate holds a layout the resolver reads (flat or per posture), through the
    /// same file system the frame is read with. Only asked before downloading art.
    private static func hasLayout(
        in candidates: [URL],
        fileSystem: any AndroidDeviceFrameFileSystem,
        debugLog: DebugLog
    ) async -> Bool {
        var misses: [String] = []
        for directory in candidates {
            for path in AndroidDeviceArtManifest.layoutPaths.sorted() {
                let url = directory.appendingPathComponent(path, isDirectory: false)
                do {
                    _ = try await fileSystem.readFile(at: url, maximumBytes: maximumManifestBytes)
                    return true
                } catch {
                    misses.append("\(url.path): \(error)")
                }
            }
        }
        debugLog("android_device_frame_no_local_skin", ["misses": misses.joined(separator: "; ")])
        return false
    }

    /// The skin folder of the AVD's hardware profile (`hw.device.name`), or nil when absent.
    static func hardwareModel(in config: AndroidAVDConfig) -> String? {
        config.value(for: "hw.device.name").flatMap(skinFolderName(forHardwareProfile:))
    }

    /// Android Studio's skin folder for a hardware profile id: current ids already are the folder
    /// (`pixel_8`); legacy ones carry spaces and capitals (`Nexus 5` → `nexus_5`). Nil when empty
    /// or not a plain folder name.
    static func skinFolderName(forHardwareProfile profile: String) -> String? {
        let folder = profile.trimmingCharacters(in: .whitespaces)
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
        guard isSafeAVDName(folder) else { return nil }
        return folder
    }

    /// `<sdk>/skins/<hw.device.name>` under each SDK root; none when the profile is absent or
    /// not a plain folder name.
    static func hardwareProfileSkinCandidates(config: AndroidAVDConfig, sdkRoots: [URL]) -> [URL] {
        guard let model = hardwareModel(in: config) else { return [] }
        return sdkRoots.map {
            $0.appendingPathComponent("skins", isDirectory: true)
                .appendingPathComponent(model, isDirectory: true)
                .standardizedFileURL
        }
    }

    /// Where a `skin.path` may live, in the Emulator's order: an absolute path as is; a relative
    /// one under each SDK root (`<sdk>/<path>`, then `<sdk>/skins/<path>`), then under the AVD.
    static func skinDirectoryCandidates(
        _ rawPath: String,
        avdRoot: URL,
        sdkRoots: [URL]
    ) throws -> [URL] {
        let unquoted = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !unquoted.isEmpty else { throw AndroidDeviceFrameResolutionError.missingSkinPath }
        if unquoted.hasPrefix("/") {
            return [URL(fileURLWithPath: unquoted, isDirectory: true).standardizedFileURL]
        }
        var candidates: [URL] = []
        for root in sdkRoots {
            candidates.append(root.appendingPathComponent(unquoted, isDirectory: true))
            candidates.append(
                root.appendingPathComponent("skins", isDirectory: true)
                    .appendingPathComponent(unquoted, isDirectory: true)
            )
        }
        candidates.append(avdRoot.appendingPathComponent(unquoted, isDirectory: true))
        return candidates.map(\.standardizedFileURL)
    }

    /// The first candidate that has a `layout`; each miss is logged so a missing frame is
    /// traceable to the paths that were tried.
    ///
    /// A flat skin keeps `layout` at its root and is matched by screen orientation. A foldable
    /// skin has no root `layout`; it ships one folder per posture (`closed/` = cover,
    /// `default/` = inner) and the lit panel picks the folder. A foldable skin with no known
    /// posture is unavailable: the panel is never guessed.
    private static func readSkinLayout(
        _ rawPath: String,
        candidates: [URL],
        orientation: ScreenOrientation,
        posture: DevicePosture?,
        fileSystem: any AndroidDeviceFrameFileSystem,
        debugLog: DebugLog
    ) async throws -> (URL, Data, AndroidSkinLayoutSelection) {
        var lastError: (any Error)?
        for directory in candidates {
            var attempts: [(URL, AndroidSkinLayoutSelection)] = [(directory, .orientation(orientation))]
            if let posture {
                attempts.append((
                    directory.appendingPathComponent(posture.skinDirectoryName, isDirectory: true),
                    .soleDeclaredLayout
                ))
            }
            for (skinDirectory, selection) in attempts {
                let layoutURL = skinDirectory.appendingPathComponent("layout", isDirectory: false)
                do {
                    let data = try await fileSystem.readFile(at: layoutURL, maximumBytes: maximumManifestBytes)
                    return (skinDirectory, data, selection)
                } catch {
                    debugLog(
                        "android_device_frame_skin_candidate_missing",
                        [
                            "skinPath": rawPath,
                            "candidate": skinDirectory.path,
                            "posture": posture?.rawValue ?? "none",
                            "error": String(describing: error),
                        ]
                    )
                    lastError = error
                }
            }
        }
        throw lastError ?? AndroidDeviceFrameResolutionError.missingSkinPath
    }

    private static func assetURL(named name: String, in directory: URL) throws -> URL {
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\") else {
            throw AndroidDeviceFrameResolutionError.unsafeAssetPath
        }
        let root = directory.standardizedFileURL
        let asset = root.appendingPathComponent(name, isDirectory: false).standardizedFileURL
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard asset.path.hasPrefix(prefix) else {
            throw AndroidDeviceFrameResolutionError.unsafeAssetPath
        }
        return asset
    }

    private static func defaultDebugLog(_ event: String, _ context: [String: String]) {
        let fields = context
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        AndroidLog.deviceFrame.debug("\(event, privacy: .private) \(fields, privacy: .private)")
    }
}

private struct AndroidAVDSkinCacheKey: Hashable, Sendable {
    let avdName: String
    let orientation: ScreenOrientation
    let posture: DevicePosture?
}

/// How a `layout` file's `layouts { … }` block is chosen.
private enum AndroidSkinLayoutSelection: Sendable, Equatable {
    /// A flat skin: the block named after the screen orientation.
    case orientation(ScreenOrientation)
    /// A posture folder (`closed/`, `default/`) already fixes the panel, so the block's name is
    /// not an orientation claim (the inner panel's art is a `landscape` layout holding a
    /// `portrait` part). The folder must declare exactly one layout.
    case soleDeclaredLayout
}

private extension DevicePosture {
    /// The folder of the official Android Studio foldable skin that holds this posture's art.
    var skinDirectoryName: String {
        switch self {
        case .folded: "closed"
        case .unfolded: "default"
        }
    }
}

private struct AndroidResolvedAVDSkin: Sendable {
    let frameSize: ScreenPixelSize
    let displayRect: ScreenRect
    let cornerRadii: DeviceFrameCornerRadii
    let sourceRevision: String
    let layers: [DeviceFrameLayer]

    func makeFrame(screenGeometry: ScreenGeometry) throws -> PlatformDeviceFrame {
        return try PlatformDeviceFrame(
            screenGeometry: screenGeometry,
            frameSize: frameSize,
            displayRect: displayRect,
            cornerRadii: cornerRadii,
            sourceRevision: sourceRevision,
            layers: layers
        )
    }
}

struct AndroidAVDConfig: Sendable {
    private let values: [String: String]

    static func parse(_ data: Data) throws -> Self {
        guard let text = String(data: data, encoding: .utf8) else {
            throw AndroidDeviceFrameResolutionError.invalidConfigEncoding
        }
        var values: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \Character.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }
            guard let separator = line.firstIndex(of: "=") else { continue }
            let key = line[..<separator].trimmingCharacters(in: .whitespacesAndNewlines)
            let rawValue = line[line.index(after: separator)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            values[key] = Self.unquote(rawValue)
        }
        return Self(values: values)
    }

    func value(for key: String) -> String? { values[key] }

    private static func unquote(_ value: String) -> String {
        guard value.count >= 2,
              let first = value.first,
              (first == "\"" || first == "'"),
              value.last == first
        else {
            return value
        }
        return String(value.dropFirst().dropLast())
    }
}

private struct AndroidAVDSkinLayout: Sendable {
    private let roots: [AndroidSkinSyntaxNode]

    static func parse(_ data: Data) throws -> Self {
        guard let text = String(data: data, encoding: .utf8) else {
            throw AndroidDeviceFrameResolutionError.invalidLayoutEncoding
        }
        var parser = AndroidSkinSyntaxParser(text: text)
        return Self(roots: try parser.parse())
    }

    /// The one artwork part `layout` places (every part but the display's `device`).
    private static func artPartName(in layout: AndroidSkinSyntaxNode) throws -> String {
        let artParts = layout.children.compactMap { child -> String? in
            guard child.name.hasPrefix("part"),
                  let name = child.property(named: "name"), name != "device"
            else { return nil }
            return name
        }
        guard artParts.count == 1, let only = artParts.first else {
            throw AndroidDeviceFrameResolutionError.missingLayoutPart("artwork")
        }
        return only
    }

    func plan(selection: AndroidSkinLayoutSelection) throws -> AndroidAVDSkinPlan {
        guard let parts = root(named: "parts"),
              let device = parts.child(named: "device"),
              let display = device.child(named: "display"),
              let layouts = root(named: "layouts")
        else {
            throw AndroidDeviceFrameResolutionError.missingLayoutVariant("parts/layouts")
        }
        let variantLayout: AndroidSkinSyntaxNode
        let artName: String
        switch selection {
        case let .orientation(orientation):
            let layoutName: String
            switch orientation {
            case .portrait: layoutName = "portrait"
            case .landscape: layoutName = "landscape"
            case .unknown: throw AndroidDeviceFrameResolutionError.unknownScreenOrientation
            }
            guard let found = layouts.child(named: layoutName) else {
                throw AndroidDeviceFrameResolutionError.missingLayoutVariant(layoutName)
            }
            variantLayout = found
            // The art part is the one named after the layout when the layout places it (a skin may
            // place more parts, as controls); otherwise the layout's only art part: Pixel Tablet's
            // `landscape` layout places the part called `portrait`.
            let placesNamesake = found.children.contains { child in
                child.name.hasPrefix("part") && child.property(named: "name") == layoutName
            }
            artName = placesNamesake && parts.child(named: layoutName) != nil
                ? layoutName
                : try Self.artPartName(in: found)
        case .soleDeclaredLayout:
            guard layouts.children.count == 1, let found = layouts.children.first else {
                throw AndroidDeviceFrameResolutionError.missingLayoutVariant("sole")
            }
            variantLayout = found
            artName = try Self.artPartName(in: found)
        }
        guard let variantPart = parts.child(named: artName),
              let background = variantPart.child(named: "background"),
              let backgroundImageName = background.property(named: "image")
        else {
            throw AndroidDeviceFrameResolutionError.missingLayoutVariant(artName)
        }

        let frameWidth = try variantLayout.integerProperty(named: "width")
        let frameHeight = try variantLayout.integerProperty(named: "height")
        let displayWidth = try display.doubleProperty(named: "width")
        let displayHeight = try display.doubleProperty(named: "height")
        let displayX = try display.doubleProperty(named: "x")
        let displayY = try display.doubleProperty(named: "y")
        let devicePart = try variantLayout.part(named: "device")
        let deviceX = try devicePart.doubleProperty(named: "x")
        let deviceY = try devicePart.doubleProperty(named: "y")
        let deviceRotation = try devicePart.rotation()
        let artPart = try variantLayout.part(named: artName)
        let artX = try artPart.doubleProperty(named: "x")
        let artY = try artPart.doubleProperty(named: "y")
        guard try artPart.rotation() == 0 else {
            throw AndroidDeviceFrameResolutionError.rotatedArtworkPart
        }
        let radius = try display.optionalDoubleProperty(named: "corner_radius") ?? 0
        let cornerRadii = try DeviceFrameCornerRadii(
            topLeft: radius,
            topRight: radius,
            bottomRight: radius,
            bottomLeft: radius
        )
        let displayRect = try transformedDisplayRect(
            displayX: displayX,
            displayY: displayY,
            displayWidth: displayWidth,
            displayHeight: displayHeight,
            deviceX: deviceX,
            deviceY: deviceY,
            rotation: deviceRotation
        )
        let maskImageName = variantPart
            .child(named: "foreground")?
            .property(named: "mask")
        return try AndroidAVDSkinPlan(
            frameSize: ScreenPixelSize(width: frameWidth, height: frameHeight),
            displayRect: displayRect,
            artworkOrigin: AndroidFramePoint(x: artX, y: artY),
            backgroundImageName: backgroundImageName,
            maskImageName: maskImageName,
            cornerRadii: cornerRadii
        )
    }

    private func root(named name: String) -> AndroidSkinSyntaxNode? {
        roots.first { $0.name == name }
    }

    private func transformedDisplayRect(
        displayX: Double,
        displayY: Double,
        displayWidth: Double,
        displayHeight: Double,
        deviceX: Double,
        deviceY: Double,
        rotation: Int
    ) throws -> ScreenRect {
        switch rotation {
        case 0:
            return try ScreenRect(
                x: deviceX + displayX,
                y: deviceY + displayY,
                width: displayWidth,
                height: displayHeight
            )
        case 1:
            return try ScreenRect(
                x: deviceX - displayY - displayHeight,
                y: deviceY + displayX,
                width: displayHeight,
                height: displayWidth
            )
        case 2:
            return try ScreenRect(
                x: deviceX - displayX - displayWidth,
                y: deviceY - displayY - displayHeight,
                width: displayWidth,
                height: displayHeight
            )
        case 3:
            return try ScreenRect(
                x: deviceX + displayY,
                y: deviceY - displayX - displayWidth,
                width: displayHeight,
                height: displayWidth
            )
        default:
            throw AndroidDeviceFrameResolutionError.unsupportedDeviceRotation(rotation)
        }
    }
}

private struct AndroidAVDSkinPlan: Sendable {
    let frameSize: ScreenPixelSize
    let displayRect: ScreenRect
    let artworkOrigin: AndroidFramePoint
    let backgroundImageName: String
    let maskImageName: String?
    let cornerRadii: DeviceFrameCornerRadii

    init(
        frameSize: ScreenPixelSize,
        displayRect: ScreenRect,
        artworkOrigin: AndroidFramePoint,
        backgroundImageName: String,
        maskImageName: String?,
        cornerRadii: DeviceFrameCornerRadii
    ) throws {
        guard displayRect.x + displayRect.width <= Double(frameSize.width),
              displayRect.y + displayRect.height <= Double(frameSize.height)
        else {
            throw AndroidDeviceFrameResolutionError.displayOutsideFrame
        }
        self.frameSize = frameSize
        self.displayRect = displayRect
        self.artworkOrigin = artworkOrigin
        self.backgroundImageName = backgroundImageName
        self.maskImageName = maskImageName
        self.cornerRadii = cornerRadii
    }

    func backgroundDestination(for imageSize: ScreenPixelSize) throws -> ScreenRect {
        let frameWidth = Double(frameSize.width)
        let frameHeight = Double(frameSize.height)
        if imageSize == frameSize {
            return try ScreenRect(x: 0, y: 0, width: frameWidth, height: frameHeight)
        }
        let destination = try ScreenRect(
            x: artworkOrigin.x,
            y: artworkOrigin.y,
            width: Double(imageSize.width),
            height: Double(imageSize.height)
        )
        guard destination.x + destination.width <= frameWidth,
              destination.y + destination.height <= frameHeight
        else {
            throw AndroidDeviceFrameResolutionError.backgroundOutsideFrame
        }
        return destination
    }

    func maskDestination(for imageSize: ScreenPixelSize) throws -> ScreenRect {
        if imageSize.width == Int(displayRect.width), imageSize.height == Int(displayRect.height) {
            return displayRect
        }
        if imageSize == frameSize {
            return try ScreenRect(
                x: 0,
                y: 0,
                width: Double(frameSize.width),
                height: Double(frameSize.height)
            )
        }
        throw AndroidDeviceFrameResolutionError.unsupportedMaskDimensions
    }
}

private struct AndroidFramePoint: Sendable {
    let x: Double
    let y: Double
}

private struct AndroidSkinSyntaxNode: Sendable {
    let name: String
    let values: [String]
    let children: [AndroidSkinSyntaxNode]

    func child(named name: String) -> Self? {
        children.first { $0.name == name }
    }

    func property(named name: String) -> String? {
        child(named: name)?.values.first
    }

    func doubleProperty(named name: String) throws -> Double {
        guard let raw = property(named: name),
              let value = Double(raw), value.isFinite
        else {
            throw AndroidDeviceFrameResolutionError.invalidLayoutValue(name)
        }
        return value
    }

    func optionalDoubleProperty(named name: String) throws -> Double? {
        guard property(named: name) != nil else { return nil }
        return try doubleProperty(named: name)
    }

    func integerProperty(named name: String) throws -> Int {
        let value = try doubleProperty(named: name)
        guard value > 0, value.rounded() == value, value <= Double(Int.max) else {
            throw AndroidDeviceFrameResolutionError.invalidLayoutValue(name)
        }
        return Int(value)
    }

    func part(named desiredName: String) throws -> Self {
        guard let matchingPart = children.first(where: {
            $0.name.hasPrefix("part") && $0.property(named: "name") == desiredName
        }) else {
            throw AndroidDeviceFrameResolutionError.missingLayoutPart(desiredName)
        }
        return matchingPart
    }

    func rotation() throws -> Int {
        guard let raw = property(named: "rotation") else { return 0 }
        guard let value = Int(raw), (0...3).contains(value) else {
            throw AndroidDeviceFrameResolutionError.invalidLayoutValue("rotation")
        }
        return value
    }
}

private struct AndroidSkinSyntaxParser {
    private var tokens: [AndroidSkinSyntaxToken]
    private var index = 0

    init(text: String) {
        tokens = AndroidSkinLexer.tokenize(text)
    }

    mutating func parse() throws -> [AndroidSkinSyntaxNode] {
        try parseBlock(untilClosingBrace: false)
    }

    private mutating func parseBlock(untilClosingBrace: Bool) throws -> [AndroidSkinSyntaxNode] {
        var nodes: [AndroidSkinSyntaxNode] = []
        while index < tokens.count {
            consumeNewlines()
            guard index < tokens.count else { break }
            if tokens[index] == .closeBrace {
                guard untilClosingBrace else {
                    throw AndroidDeviceFrameResolutionError.malformedLayout
                }
                index += 1
                return nodes
            }
            guard case let .word(name) = tokens[index] else {
                throw AndroidDeviceFrameResolutionError.malformedLayout
            }
            index += 1
            var values: [String] = []
            while index < tokens.count {
                switch tokens[index] {
                case let .word(value):
                    values.append(value)
                    index += 1
                case .openBrace:
                    index += 1
                    guard values.isEmpty else {
                        throw AndroidDeviceFrameResolutionError.malformedLayout
                    }
                    let children = try parseBlock(untilClosingBrace: true)
                    nodes.append(AndroidSkinSyntaxNode(name: name, values: [], children: children))
                    consumeNewlines()
                    break
                case .newLine:
                    index += 1
                    nodes.append(AndroidSkinSyntaxNode(name: name, values: values, children: []))
                    consumeNewlines()
                    break
                case .closeBrace:
                    nodes.append(AndroidSkinSyntaxNode(name: name, values: values, children: []))
                    if untilClosingBrace {
                        index += 1
                        return nodes
                    }
                    throw AndroidDeviceFrameResolutionError.malformedLayout
                }
                if nodes.last?.name == name { break }
            }
            if index == tokens.count, nodes.last?.name != name {
                nodes.append(AndroidSkinSyntaxNode(name: name, values: values, children: []))
            }
        }
        guard !untilClosingBrace else { throw AndroidDeviceFrameResolutionError.malformedLayout }
        return nodes
    }

    private mutating func consumeNewlines() {
        while index < tokens.count, tokens[index] == .newLine {
            index += 1
        }
    }
}

private enum AndroidSkinSyntaxToken: Equatable {
    case word(String)
    case openBrace
    case closeBrace
    case newLine
}

private enum AndroidSkinLexer {
    static func tokenize(_ text: String) -> [AndroidSkinSyntaxToken] {
        var result: [AndroidSkinSyntaxToken] = []
        var buffer = ""
        var quote: Character?
        let characters = Array(text)
        var index = 0

        func flush() {
            guard !buffer.isEmpty else { return }
            result.append(.word(buffer))
            buffer.removeAll(keepingCapacity: true)
        }

        while index < characters.count {
            let character = characters[index]
            if let activeQuote = quote {
                if character == activeQuote {
                    flush()
                    quote = nil
                } else {
                    buffer.append(character)
                }
                index += 1
                continue
            }
            switch character {
            case "\"", "'":
                flush()
                quote = character
            case "{":
                flush()
                result.append(.openBrace)
            case "}":
                flush()
                result.append(.closeBrace)
            case "\n", "\r":
                flush()
                if result.last != .newLine { result.append(.newLine) }
            case "#":
                flush()
                while index < characters.count, characters[index] != "\n" {
                    index += 1
                }
                if result.last != .newLine { result.append(.newLine) }
                continue
            case "/" where index + 1 < characters.count && characters[index + 1] == "/":
                flush()
                while index < characters.count, characters[index] != "\n" {
                    index += 1
                }
                if result.last != .newLine { result.append(.newLine) }
                continue
            case let character where character.isWhitespace:
                flush()
            default:
                buffer.append(character)
            }
            index += 1
        }
        flush()
        return result
    }

}

private enum AndroidFrameImageMetadata {
    static func pixelSize(in data: Data) throws -> ScreenPixelSize {
        if isPNG(data) { return try pngPixelSize(in: data) }
        if isWebP(data) { return try webPPixelSize(in: data) }
        if isJPEG(data) { return try jpegPixelSize(in: data) }
        throw AndroidDeviceFrameResolutionError.unsupportedImageFormat
    }

    static func contentType(in data: Data) throws -> String {
        if isPNG(data) { return "image/png" }
        if isWebP(data) { return "image/webp" }
        if isJPEG(data) { return "image/jpeg" }
        throw AndroidDeviceFrameResolutionError.unsupportedImageFormat
    }

    private static func isPNG(_ data: Data) -> Bool {
        data.starts(with: Data([137, 80, 78, 71, 13, 10, 26, 10]))
    }

    private static func isWebP(_ data: Data) -> Bool {
        data.count >= 12
            && data[0..<4] == Data("RIFF".utf8)
            && data[8..<12] == Data("WEBP".utf8)
    }

    private static func isJPEG(_ data: Data) -> Bool {
        data.count >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF
    }

    private static func pngPixelSize(in data: Data) throws -> ScreenPixelSize {
        guard data.count >= 24,
              data[12..<16] == Data("IHDR".utf8)
        else {
            throw AndroidDeviceFrameResolutionError.malformedImage
        }
        return try ScreenPixelSize(
            width: Int(bigEndianUInt32(data, at: 16)),
            height: Int(bigEndianUInt32(data, at: 20))
        )
    }

    private static func webPPixelSize(in data: Data) throws -> ScreenPixelSize {
        var offset = 12
        while offset + 8 <= data.count {
            let tag = data[offset..<(offset + 4)]
            let payloadLength = Int(littleEndianUInt32(data, at: offset + 4))
            let payloadStart = offset + 8
            guard payloadLength >= 0, payloadStart <= data.count,
                  payloadLength <= data.count - payloadStart
            else {
                throw AndroidDeviceFrameResolutionError.malformedImage
            }
            let payload = data[payloadStart..<(payloadStart + payloadLength)]
            if tag == Data("VP8X".utf8) {
                guard payload.count >= 10 else { throw AndroidDeviceFrameResolutionError.malformedImage }
                let width = Int(payload[payload.startIndex + 4])
                    | Int(payload[payload.startIndex + 5]) << 8
                    | Int(payload[payload.startIndex + 6]) << 16
                let height = Int(payload[payload.startIndex + 7])
                    | Int(payload[payload.startIndex + 8]) << 8
                    | Int(payload[payload.startIndex + 9]) << 16
                return try ScreenPixelSize(width: width + 1, height: height + 1)
            }
            if tag == Data("VP8 ".utf8) {
                guard payload.count >= 10,
                      payload[payload.startIndex + 3] == 0x9D,
                      payload[payload.startIndex + 4] == 0x01,
                      payload[payload.startIndex + 5] == 0x2A
                else {
                    throw AndroidDeviceFrameResolutionError.malformedImage
                }
                let width = Int(payload[payload.startIndex + 6])
                    | (Int(payload[payload.startIndex + 7]) & 0x3F) << 8
                let height = Int(payload[payload.startIndex + 8])
                    | (Int(payload[payload.startIndex + 9]) & 0x3F) << 8
                return try ScreenPixelSize(width: width, height: height)
            }
            if tag == Data("VP8L".utf8) {
                guard payload.count >= 5, payload[payload.startIndex] == 0x2F else {
                    throw AndroidDeviceFrameResolutionError.malformedImage
                }
                let bits = UInt32(payload[payload.startIndex + 1])
                    | UInt32(payload[payload.startIndex + 2]) << 8
                    | UInt32(payload[payload.startIndex + 3]) << 16
                    | UInt32(payload[payload.startIndex + 4]) << 24
                let width = Int(bits & 0x3FFF) + 1
                let height = Int((bits >> 14) & 0x3FFF) + 1
                return try ScreenPixelSize(width: width, height: height)
            }
            offset = payloadStart + payloadLength + payloadLength % 2
        }
        throw AndroidDeviceFrameResolutionError.malformedImage
    }

    private static func jpegPixelSize(in data: Data) throws -> ScreenPixelSize {
        var index = 2
        while index + 9 <= data.count {
            guard data[index] == 0xFF else {
                throw AndroidDeviceFrameResolutionError.malformedImage
            }
            while index < data.count, data[index] == 0xFF { index += 1 }
            guard index < data.count else { break }
            let marker = data[index]
            index += 1
            if marker == 0xD8 || marker == 0xD9 { continue }
            guard index + 2 <= data.count else { break }
            let length = Int(data[index]) << 8 | Int(data[index + 1])
            guard length >= 2, index + length <= data.count else { break }
            let isStartOfFrame = (0xC0...0xC3).contains(marker)
                || (0xC5...0xC7).contains(marker)
                || (0xC9...0xCB).contains(marker)
                || (0xCD...0xCF).contains(marker)
            if isStartOfFrame {
                guard length >= 8 else { break }
                return try ScreenPixelSize(
                    width: Int(data[index + 5]) << 8 | Int(data[index + 6]),
                    height: Int(data[index + 3]) << 8 | Int(data[index + 4])
                )
            }
            index += length
        }
        throw AndroidDeviceFrameResolutionError.malformedImage
    }

    private static func bigEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset]) << 24
            | UInt32(data[offset + 1]) << 16
            | UInt32(data[offset + 2]) << 8
            | UInt32(data[offset + 3])
    }

    private static func littleEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | UInt32(data[offset + 1]) << 8
            | UInt32(data[offset + 2]) << 16
            | UInt32(data[offset + 3]) << 24
    }
}

private enum AndroidDeviceFrameResolutionError: Error, Sendable {
    case notARegularFile
    case fileTooLarge(actualBytes: Int, maximumBytes: Int)
    case invalidConfigEncoding
    case invalidLayoutEncoding
    case missingSkinPath
    case missingLayoutVariant(String)
    case missingLayoutPart(String)
    case invalidLayoutValue(String)
    case malformedLayout
    case displayOutsideFrame
    case backgroundOutsideFrame
    case unsupportedMaskDimensions
    case unsafeAssetPath
    case rotatedArtworkPart
    case unsupportedDeviceRotation(Int)
    case unknownScreenOrientation
    case unsupportedImageFormat
    case malformedImage
}
