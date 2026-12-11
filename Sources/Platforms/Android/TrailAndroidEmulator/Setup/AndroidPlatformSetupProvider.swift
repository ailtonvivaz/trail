import Foundation
import TrailInstallation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import TrailAndroidShared
import TrailRuntime

/// The Android side of platform setup: detects what is missing between "nothing" and "a Pixel 9
/// on Android 16 in the device list", and installs it into the SDK without `sdkmanager`.
///
/// Steps the service runs, per planned component: `download` (resumable, SHA-1 checked, into
/// `<sdk>/.temp`), `install` (extract, swap in), then one `createDevice` (an AVD written without
/// `avdmanager`). Licenses the caller accepted are recorded just before the first package that
/// needs them.
public struct AndroidPlatformSetupProvider: PlatformSetupProvider {
    public let platform: DevicePlatform = .android

    static let defaultDeviceName = "Trail_Pixel_9"
    static let defaultDisplayName = "Trail Pixel 9"

    private let detector: AndroidSetupDetector
    private let adbWatchFolders: @Sendable () -> [URL]
    private let manifestCache: AndroidRepositoryManifestCache
    private let downloader: AndroidPackageDownloader
    private let installer: AndroidPackageInstaller
    private let licenseStore: AndroidLicenseStore
    private let avdWriter: AndroidAVDWriter
    private let skinFetcher: AndroidSkinFetcher
    private let avdHome: URL
    private let aggregate = DownloadAggregate()

    /// The production wiring: the SDK Android tooling resolves (else `knownSDKRoot()`), the
    /// manifest cached under `cacheDirectory` (`TRAIL_HOME/cache/android-repository`).
    /// `runningEmulator` answers the id of an emulator running now (the adb tracker's view).
    public init(
        cacheDirectory: URL,
        runningEmulator: @escaping @Sendable () async -> String? = { nil }
    ) {
        let cache = AndroidRepositoryManifestCache(
            directory: cacheDirectory, fetch: Self.urlSessionFetch)
        let avdHome = AndroidAVDDeviceFrameResolver.defaultAVDDirectory()
        self.init(
            sdkRoot: { Self.resolvedSDKRoot() },
            defaultSDKRoot: Self.knownSDKRoot(),
            avdHome: avdHome,
            manifestCache: cache,
            runningEmulator: runningEmulator,
            adb: { await Self.hostAdbPresence() },
            adbWatchFolders: { Self.hostAdbWatchFolders() }
        )
    }

    package init(
        sdkRoot: @escaping @Sendable () -> URL?,
        defaultSDKRoot: URL,
        avdHome: URL,
        manifestCache: AndroidRepositoryManifestCache,
        downloader: AndroidPackageDownloader = AndroidPackageDownloader(),
        installer: AndroidPackageInstaller = AndroidPackageInstaller(),
        licenseStore: AndroidLicenseStore = AndroidLicenseStore(),
        skinFetcher: AndroidSkinFetcher = AndroidSkinFetcher(),
        runningEmulator: @escaping @Sendable () async -> String? = { nil },
        freeDiskBytes: @escaping @Sendable (URL) -> Int64? = AndroidSetupDetector.systemFreeDiskBytes,
        adb: @escaping @Sendable () async -> AndroidAdbPresence = { .none },
        adbWatchFolders: @escaping @Sendable () -> [URL] = { [] }
    ) {
        self.adbWatchFolders = adbWatchFolders
        self.manifestCache = manifestCache
        self.downloader = downloader
        self.installer = installer
        self.licenseStore = licenseStore
        self.avdWriter = AndroidAVDWriter(avdHome: avdHome)
        self.skinFetcher = skinFetcher
        self.avdHome = avdHome
        self.detector = AndroidSetupDetector(
            sdkRoot: sdkRoot,
            defaultSDKRoot: defaultSDKRoot,
            avdHome: avdHome,
            manifest: { [manifestCache] in
                do {
                    return try await manifestCache.loadManifest()
                } catch {
                    AndroidSetupLog.provider.debug(
                        "Repository manifest unavailable", ["error": .error(error)])
                    return nil
                }
            },
            runningEmulator: runningEmulator,
            freeDiskBytes: freeDiskBytes,
            licenseStore: licenseStore,
            adb: adb
        )
    }

    public func freeDiskBytes() async -> Int64? {
        detector.freeDiskBytesOnTargetVolume()
    }

    public var supportedComponents: [String] { [AndroidSetupComponent.platformTools.packagePath] }

    public func runEnded() async {
        aggregate.reset()
    }

    // MARK: - Detection

    public func detect() async -> PlatformSetupEntry {
        await detector.detect()
    }

    /// A model, an API level or a name is an add-device request: the plan is that combination's
    /// packages and always one `createDevice`, even when Android is ready. A model Trail does not
    /// know has no plan (the service then answers "nothing to set up" with the entry's status).
    public func detect(requested: PlatformSetupRunInput) async -> PlatformSetupEntry {
        let api = Self.apiLevel(of: requested)
        // Only adb (`platform-tools`) was asked for: the plan holds that package alone.
        if requested.components.contains(AndroidSetupComponent.platformTools.packagePath) {
            return await detector.detect(apiLevel: api, adbOnly: true)
        }
        guard requested.isAddDeviceRequest else { return await detector.detect(apiLevel: api) }
        guard let model = Self.model(of: requested) else {
            AndroidSetupLog.provider.debug(
                "Requested model is not one Trail creates",
                ["model": .private(requested.deviceTypeID ?? "")])
            var entry = await detector.detect(apiLevel: api)
            entry.plan = []
            entry.licenses = []
            entry.status = .needsAction
            entry.reason = .deviceMissing
            return entry
        }
        return await detector.detect(
            apiLevel: api, adding: AndroidSetupDetector.AddDevice(model: model, name: requested.deviceName))
    }

    private static func model(of input: PlatformSetupRunInput) -> AndroidDeviceModel? {
        AndroidDeviceModels.model(id: input.deviceTypeID ?? AndroidSetupDetector.profileID)
    }

    private static func apiLevel(of input: PlatformSetupRunInput) -> Int {
        input.systemVersion.flatMap { Int($0) } ?? AndroidSetupDetector.defaultAPILevel
    }

    // MARK: - Discarding partial work

    /// After a cancel the person asked for: removes Trail's own leftovers in `<sdk>/.temp`
    /// (`trail-*.zip.part` partial downloads, `x-*` extraction folders) and nothing else, so the
    /// SDK and anything another tool keeps in `.temp` stay as they were.
    public func discardPartialWork() async {
        let tempRoot = detector.targetSDKRoot().appendingPathComponent(".temp", isDirectory: true)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: tempRoot.path)
        } catch {
            AndroidSetupLog.provider.debug(
                "Nothing to discard: the temp folder could not be listed",
                ["error": .error(error)]
            )
            return
        }
        for name in names where Self.isTrailLeftover(name) {
            let url = tempRoot.appendingPathComponent(name)
            do {
                try FileManager.default.removeItem(at: url)
                AndroidSetupLog.provider.debug("Discarded partial work", ["name": .private(name)])
            } catch {
                AndroidSetupLog.provider.debug(
                    "Partial work could not be discarded",
                    ["name": .private(name), "error": .error(error)]
                )
            }
        }
    }

    static func isTrailLeftover(_ name: String) -> Bool {
        (name.hasPrefix("trail-") && (name.hasSuffix(".zip.part") || name.hasSuffix(".zip")))
            || name.hasPrefix("x-")
    }

    // MARK: - Running a step

    public func run(
        _ step: PlatformSetupStepKind,
        input: PlatformSetupRunInput,
        progress: @escaping @Sendable (PlatformSetupProgress) -> Void
    ) async throws {
        do {
            switch step {
            case .download: try await download(input: input, progress: progress)
            case .install: try await install(input: input, progress: progress)
            case .createDevice: try await createDevice(input: input, progress: progress)
            }
            if step == .createDevice { aggregate.reset() }
        } catch is CancellationError {
            aggregate.reset()
            throw CancellationError()
        } catch {
            aggregate.reset()
            throw Self.map(error)
        }
    }

    private func download(
        input: PlatformSetupRunInput,
        progress: @escaping @Sendable (PlatformSetupProgress) -> Void
    ) async throws {
        let sdk = detector.targetSDKRoot()
        let component = try Self.component(of: input)
        progress(PlatformSetupProgress(phase: .preparing))

        guard let manifest = try await loadManifest(),
            let package = manifest.latest(path: component.packagePath),
            let archive = package.archive(os: detector.host.os, arch: detector.host.arch)
        else {
            AndroidSetupLog.provider.debug(
                "Package not in the manifest", ["package": .private(component.packagePath)])
            throw PlatformSetupRunError.failed(.server, detail: "package not in the repository manifest")
        }

        try acceptLicenses(
            for: package, component: component, input: input, sdk: sdk)

        // The job's bar is one: the sum of every download the plan still needs.
        if !aggregate.isActive {
            let entry = await detect(requested: input)
            let total = entry.plan.filter { $0.kind == .download }.compactMap(\.downloadBytes).reduce(0, +)
            aggregate.begin(total: max(total, archive.sizeBytes))
        }

        let tempRoot = sdk.appendingPathComponent(".temp", isDirectory: true)
        let stem = Self.zipStem(path: package.path, revision: package.revision)
        let partial = tempRoot.appendingPathComponent("\(stem).zip.part")
        let destination = tempRoot.appendingPathComponent("\(stem).zip")

        let resumedFrom = Self.fileSize(at: partial)
        let reporter = DownloadReporter(
            aggregate: aggregate, resumedFrom: resumedFrom > 0 ? resumedFrom : nil, emit: progress)
        _ = try await downloader.download(
            from: archive.url,
            expectedSize: archive.sizeBytes,
            expectedSHA1: archive.sha1,
            partialURL: partial,
            destinationURL: destination,
            progress: { done, total in reporter.report(done: done, total: total) }
        )
        aggregate.complete(componentBytes: archive.sizeBytes)
    }

    private func install(
        input: PlatformSetupRunInput,
        progress: @escaping @Sendable (PlatformSetupProgress) -> Void
    ) async throws {
        let sdk = detector.targetSDKRoot()
        let component = try Self.component(of: input)
        progress(PlatformSetupProgress(phase: .installing))
        guard let manifest = try await loadManifest(),
            let package = manifest.latest(path: component.packagePath)
        else {
            AndroidSetupLog.provider.debug(
                "Package not in the manifest at install", ["package": .private(component.packagePath)])
            throw PlatformSetupRunError.failed(.server, detail: "package not in the repository manifest")
        }
        guard let zip = Self.downloadedZip(path: package.path, revision: package.revision, sdk: sdk) else {
            AndroidSetupLog.provider.debug(
                "No downloaded package to install", ["package": .private(component.packagePath)])
            throw PlatformSetupRunError.failed(.unknown, detail: "downloaded package not found")
        }
        try await installer.install(zip: zip, package: component.packagePath, sdkRoot: sdk)
    }

    private func createDevice(
        input: PlatformSetupRunInput,
        progress: @escaping @Sendable (PlatformSetupProgress) -> Void
    ) async throws {
        let sdk = detector.targetSDKRoot()
        let api = Self.apiLevel(of: input)
        guard let model = Self.model(of: input) else {
            throw PlatformSetupRunError.failed(.unknown, detail: "unknown device model")
        }
        progress(PlatformSetupProgress(phase: .creating))
        let skin = await skinFetcher.fetchSkin(profile: model.id, sdkRoot: sdk)
        try Task.checkCancellation()
        // Without a request the device is Trail's default Pixel 9; with one it is named as asked
        // (else after the model). The writer makes the name unique among the AVDs there.
        let displayName: String
        let name: String
        if input.isAddDeviceRequest {
            displayName = input.deviceName ?? model.name
            name = AndroidDeviceModels.avdIdentifier(from: displayName)
        } else {
            displayName = Self.defaultDisplayName
            name = Self.defaultDeviceName
        }
        let spec = AndroidAVDSpec(
            name: name,
            displayName: displayName,
            apiLevel: api,
            profileID: model.id,
            screenWidth: model.screenWidth,
            screenHeight: model.screenHeight,
            density: model.density,
            skinPath: skin
        )
        let created = try avdWriter.write(spec)
        AndroidSetupLog.provider.debug(
            "AVD created", ["name": .private(created), "api": .public(api)])
    }

    // MARK: - Licenses

    /// Records the license of `package` when the caller accepted it and the SDK does not have it yet.
    private func acceptLicenses(
        for package: AndroidRepositoryPackage,
        component: AndroidSetupComponent,
        input: PlatformSetupRunInput,
        sdk: URL
    ) throws {
        let id = package.licenseID ?? component.fallbackLicenseID
        guard !licenseStore.isAccepted(id, sdkRoot: sdk) else { return }
        guard input.acceptedLicenses.contains(id) else {
            AndroidSetupLog.provider.debug(
                "License not accepted for this run", ["license": .private(id)])
            throw PlatformSetupRunError.failed(.unknown, detail: "license \(id) not accepted")
        }
        try licenseStore.accept([id], sdkRoot: sdk)
    }

    public func licenseText(id: String) async throws -> String {
        do {
            if let text = try await loadManifest()?.licenses[id] { return text }
        } catch {
            AndroidSetupLog.provider.debug(
                "License text unavailable", ["license": .private(id), "error": .error(error)])
        }
        throw TrailError(
            code: .targetNotFound,
            message: "This platform has no license with that id.",
            details: [.init(key: "platform", value: platform.rawValue), .init(key: "id", value: id)]
        )
    }

    // MARK: - Helpers

    private func loadManifest() async throws -> AndroidRepositoryManifest? {
        do {
            return try await manifestCache.loadManifest()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AndroidSetupLog.provider.debug(
                "Repository manifest could not be loaded", ["error": .error(error)])
            throw error
        }
    }

    private static func component(of input: PlatformSetupRunInput) throws -> AndroidSetupComponent {
        guard let path = input.component, let component = AndroidSetupComponent(packagePath: path) else {
            throw PlatformSetupRunError.failed(
                .unknown, detail: "step without a known component: \(input.component ?? "nil")")
        }
        return component
    }

    /// The file stem of the zip a download of this package revision leaves in `<sdk>/.temp`.
    static func zipStem(path: String, revision: AndroidRepositoryRevision) -> String {
        "trail-\(AndroidPackageInstaller.sanitize(path))-\(revision)"
    }

    /// The zip a finished download of exactly this revision left in `<sdk>/.temp`, if it is there.
    static func downloadedZip(path: String, revision: AndroidRepositoryRevision, sdk: URL) -> URL? {
        let url = sdk.appendingPathComponent(".temp", isDirectory: true)
            .appendingPathComponent("\(zipStem(path: path, revision: revision)).zip")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private static func fileSize(at url: URL) -> Int64 {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return (attributes[.size] as? NSNumber)?.int64Value ?? 0
        } catch {
            AndroidSetupLog.provider.debug(
                "Partial download size unreadable", ["path": .private(url.path), "error": .error(error)])
            return 0
        }
    }

    /// Maps what the downloader, installer, license store, AVD writer and manifest throw to the
    /// contract's failure classes.
    static func map(_ error: any Error) -> any Error {
        if error is PlatformSetupRunError || error is CancellationError { return error }
        let name: String
        switch error {
        case let error as AndroidPackageDownloadError: name = error.failureClassName
        case let error as AndroidPackageInstallError: name = error.failureClassName
        case let error as AndroidLicenseError: name = error.failureClassName
        case let error as AndroidAVDWriteError: name = error.failureClassName
        case let error as AndroidRepositoryManifestError:
            switch error {
            case .malformedXML: name = "unknown"
            case .noCachedManifest: name = "network"
            }
        default:
            name = AndroidPackageDownloadError.classify(error).failureClassName
        }
        let failureClass = PlatformSetupFailureClass(rawValue: name) ?? .unknown
        return PlatformSetupRunError.failed(failureClass, detail: String(describing: error))
    }

    // MARK: - Environment

    /// The SDK the host tooling finds: `ANDROID_HOME`, `ANDROID_SDK_ROOT`, then the Android Studio
    /// default, whichever exists first.
    static func resolvedSDKRoot() -> URL? {
        AndroidAVDDeviceFrameResolver.defaultSDKRoots().first {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
    }

    /// The adb the resolver picks on this Mac (override/env → PATH → Homebrew's bin → known SDK). One in a real
    /// `platform-tools` folder counts as present; a loose one counts only when `adb version` runs, checked once
    /// per binary (`health` remembers the answer until the file changes).
    static func hostAdbPresence(
        resolver: AndroidHostToolResolver = AndroidHostToolResolver(),
        environment: AndroidHostEnvironment = .process,
        executor: any AndroidCommandExecuting = AndroidSubprocessCommandExecutor(),
        health: AndroidLooseAdbHealth = .shared
    ) async -> AndroidAdbPresence {
        let tool: AndroidResolvedHostTool
        do {
            tool = try resolver.resolve(.adb, environment: environment)
        } catch {
            AndroidSetupLog.provider.debug("No adb on this Mac", ["error": .error(error)])
            return .none
        }
        switch AndroidAdbInstallation.inspect(executablePath: tool.executablePath) {
        case let .revisioned(_, revision):
            return .revisioned(path: tool.executablePath, revision: revision)
        case .loose:
            let runs = await health.runs(executablePath: tool.executablePath, executor: executor)
            return runs ? .loose(path: tool.executablePath) : .none
        }
    }

    /// The PATH folders, the package managers' bin folders and the real folder of the adb in use: where an adb
    /// appears or disappears without touching the SDK.
    static func hostAdbWatchFolders(
        resolver: AndroidHostToolResolver = AndroidHostToolResolver(),
        environment: AndroidHostEnvironment = .process
    ) -> [URL] {
        var folders = (environment.variables["PATH"] ?? "").split(separator: ":").map { String($0) }
        folders += environment.packageManagerDirectories
        do {
            let adb = try resolver.resolve(.adb, environment: environment)
            folders.append(
                URL(fileURLWithPath: adb.executablePath).resolvingSymlinksInPath().deletingLastPathComponent().path)
        } catch {
            AndroidSetupLog.watcher.debug("No adb to watch yet", ["error": .error(error)])
        }
        var seen = Set<String>()
        return folders.filter { $0.hasPrefix("/") && seen.insert($0).inserted }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// Android Studio's default SDK folder on this host, where setup installs when no SDK resolves.
    static func knownSDKRoot() -> URL {
        #if os(macOS)
            let relative = "Library/Android/sdk"
        #else
            let relative = "Android/Sdk"
        #endif
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(relative, isDirectory: true)
    }

    /// Conditional GET of a repository XML (`If-Modified-Since`); 304 answers no body.
    static let urlSessionFetch: AndroidRepositoryManifestCache.Fetch = { url, ifModifiedSince in
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        if let ifModifiedSince {
            request.setValue(Self.httpDate.string(from: ifModifiedSince), forHTTPHeaderField: "If-Modified-Since")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let lastModified = (http.value(forHTTPHeaderField: "Last-Modified")).flatMap(Self.httpDate.date(from:))
        switch http.statusCode {
        case 304: return (nil, lastModified ?? ifModifiedSince)
        case 200: return (data, lastModified)
        default: throw URLError(.badServerResponse)
        }
    }

    private static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    // MARK: - Re-detection

    /// Signals when names change in the SDK, in the system-image folder that matters, in the AVD
    /// folder and in the folders adb is looked up in (a `brew install`/`uninstall` of the cask), no content
    /// read. A nonexistent folder is watched through its nearest parent.
    public func changes() -> AsyncStream<Void> {
        let sdk = detector.targetSDKRoot()
        let image = sdk.appendingPathComponent(
            "system-images/android-\(AndroidSetupDetector.defaultAPILevel)/\(AndroidSetupDetector.imageTag)",
            isDirectory: true)
        let targets = [sdk, image, avdHome] + adbWatchFolders()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let watcher = AndroidSetupDirectoryWatcher(targets: targets) { continuation.yield(()) }
            continuation.onTermination = { _ in watcher.stop() }
        }
    }
}

// MARK: - Progress

/// The job's single download bar: the total over every download the plan needs, and what earlier
/// components already finished. Reset when a run ends (failure, cancel or the device is created).
private final class DownloadAggregate: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64?
    private var base: Int64 = 0

    var isActive: Bool { lock.withLock { total != nil } }

    func begin(total: Int64) {
        lock.withLock {
            self.total = total
            base = 0
        }
    }

    func complete(componentBytes: Int64) {
        lock.withLock { base += componentBytes }
    }

    func reset() {
        lock.withLock {
            total = nil
            base = 0
        }
    }

    func snapshot() -> (base: Int64, total: Int64?) {
        lock.withLock { (base, total) }
    }
}

/// Turns the downloader's per-package byte counts into job-wide progress, at most once per step of
/// `granularity` bytes (the service wakes observers on every update).
private final class DownloadReporter: @unchecked Sendable {
    private static let granularity: Int64 = 256 * 1024

    private let aggregate: DownloadAggregate
    private let emit: @Sendable (PlatformSetupProgress) -> Void
    private let lock = NSLock()
    private var resumedFrom: Int64?
    private var lastEmitted: Int64 = -1

    init(
        aggregate: DownloadAggregate,
        resumedFrom: Int64?,
        emit: @escaping @Sendable (PlatformSetupProgress) -> Void
    ) {
        self.aggregate = aggregate
        self.resumedFrom = resumedFrom
        self.emit = emit
    }

    func report(done: Int64, total: Int64) {
        let resumed: Int64?? = lock.withLock {
            let first = lastEmitted < 0
            guard first || done >= total || done - lastEmitted >= Self.granularity else { return nil }
            lastEmitted = done
            let carried = resumedFrom
            resumedFrom = nil
            return .some(carried)
        }
        guard let resumed else { return }
        let state = aggregate.snapshot()
        emit(
            PlatformSetupProgress(
                phase: .downloading,
                bytesDone: state.base + done,
                bytesTotal: state.total ?? total,
                resumedFromBytes: resumed
            )
        )
    }
}

// MARK: - Watching

/// Folder watchers (`DirectoryChangeWatcher`: kqueue on the Mac, inotify on Linux). Any event signals
/// and re-resolves the watched set, so a folder that appears later (the image path, a first AVD) is picked up.
private final class AndroidSetupDirectoryWatcher: @unchecked Sendable {
    private let targets: [URL]
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "trail.android.setup.watcher")
    private let lock = NSLock()
    private var watchers: [String: DirectoryChangeWatcher] = [:]
    private var stopped = false

    init(targets: [URL], onChange: @escaping @Sendable () -> Void) {
        self.targets = targets
        self.onChange = onChange
        refresh()
    }

    func stop() {
        lock.withLock {
            stopped = true
            for watcher in watchers.values { watcher.cancel() }
            watchers.removeAll()
        }
    }

    private func refresh() {
        let wanted = Set(targets.map { Self.nearestExisting($0).standardizedFileURL.path })
        lock.withLock {
            guard !stopped else { return }
            for (path, watcher) in watchers where !wanted.contains(path) {
                watcher.cancel()
                watchers[path] = nil
            }
            for path in wanted where watchers[path] == nil {
                do {
                    let watcher = try DirectoryChangeWatcher(path: path, queue: queue) { [weak self] events in
                        guard let self else { return }
                        // A folder that went is watched again at its nearest existing parent.
                        if !events.isDisjoint(with: [.removed, .renamed]) { self.forget(path) }
                        self.refresh()
                        self.onChange()
                    }
                    watchers[path] = watcher
                    watcher.start()
                } catch {
                    AndroidSetupLog.watcher.debug(
                        "Folder could not be watched", ["path": .private(path), "error": .error(error)])
                }
            }
        }
    }

    private func forget(_ path: String) {
        lock.withLock {
            watchers[path]?.cancel()
            watchers[path] = nil
        }
    }

    private static func nearestExisting(_ url: URL) -> URL {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }
        return probe
    }
}

/// Whether a loose adb runs (`adb version` exits 0 within 5 s), remembered per binary: the answer holds
/// until the file's modification date or size changes, so detection spawns adb once, not on every pass.
package actor AndroidLooseAdbHealth {
    package static let shared = AndroidLooseAdbHealth()

    private struct Stamp: Equatable {
        let path: String
        let modified: Date?
        let size: Int64?
    }

    private var remembered: (stamp: Stamp, runs: Bool)?

    package init() {}

    package func runs(executablePath: String, executor: any AndroidCommandExecuting) async -> Bool {
        let stamp = Self.stamp(executablePath)
        if let remembered, remembered.stamp == stamp { return remembered.runs }
        let runs: Bool
        do {
            let result = try await executor.run(
                AndroidCommand(executable: executablePath, arguments: ["version"]),
                timeoutNanoseconds: 5_000_000_000)
            runs = result.termination.succeeded
            if !runs {
                AndroidSetupLog.provider.debug(
                    "Loose adb does not run; setup downloads platform-tools", ["path": .private(executablePath)])
            }
        } catch is CancellationError {
            // Not an answer about the binary: ask again next time.
            AndroidSetupLog.provider.debug("Loose adb check cancelled", ["path": .private(executablePath)])
            return false
        } catch {
            AndroidSetupLog.provider.debug(
                "Loose adb failed; setup downloads platform-tools",
                ["path": .private(executablePath), "error": .error(error)])
            runs = false
        }
        remembered = (stamp, runs)
        return runs
    }

    /// `FileManager.attributesOfItem` (not `URL.resourceValues`, which caches per URL) of the real binary.
    private static func stamp(_ path: String) -> Stamp {
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: real)
            return Stamp(
                path: real,
                modified: attributes[.modificationDate] as? Date,
                size: (attributes[.size] as? NSNumber)?.int64Value)
        } catch {
            AndroidSetupLog.provider.debug(
                "Loose adb attributes unreadable", ["path": .private(real), "error": .error(error)])
            return Stamp(path: real, modified: nil, size: nil)
        }
    }
}
