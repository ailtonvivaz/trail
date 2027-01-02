import Foundation
import Observation
import TrailClient
import TrailLogging

/// What each platform needs before it has a device, and the setup job that gets it there, as the
/// daemon pushes it (`platformSetup` topic). The actions only ask the daemon: nothing here edits
/// the snapshot, the new state comes back on the topic (from this app, the CLI or the MCP alike).
@MainActor
@Observable
final class PlatformSetupController {
    /// Where a running download stands, so the bar and the byte count never go backwards while the
    /// same step runs (the daemon's numbers can dip: a retry, a re-measure).
    struct Progress: Equatable {
        var bytesDone: Int64
        var fraction: Double
    }

    /// The last value the daemon pushed; nil until the first one arrives.
    /// Its jobs are the platforms' own; an engine's job is in `engineJobs`.
    private(set) var snapshot: TrailPlatformSetupSnapshot?
    /// The last job that installed or removed each platform's app instance engine.
    private(set) var engineJobs: [DevicePlatform: TrailPlatformSetupJob] = [:]
    /// As `notices`, next to the engine's row.
    private(set) var engineNotices: [DevicePlatform: LocalizedStringResource] = [:]
    /// A failed action, shown next to the platform's row for a few seconds (a small failure is a
    /// notice, never an alert).
    private(set) var notices: [DevicePlatform: LocalizedStringResource] = [:]
    /// License texts already read, by license id.
    private(set) var licenseTexts: [String: String] = [:]
    private(set) var licenseFailures: Set<String> = []

    private var progressFloors: [DevicePlatform: (step: String, progress: Progress)] = [:]
    private let service: (any DesktopPlatformSetupServicing)?
    private var follow: Task<Void, Never>?
    private var noticeTasks: [DevicePlatform: Task<Void, Never>] = [:]
    private var engineNoticeTasks: [DevicePlatform: Task<Void, Never>] = [:]

    init(service: (any DesktopPlatformSetupServicing)? = nil) {
        self.service = service
    }

    // MARK: Reading

    func entry(for platform: DevicePlatform) -> TrailPlatformSetupEntry? {
        snapshot?.platforms.first { $0.platform == platform }
    }

    /// The platform's app instance engine; nil when this Mac cannot run one.
    func engine(for platform: DevicePlatform) -> InstanceEngine? {
        InstanceEngine(entry: entry(for: platform), job: engineJobs[platform])
    }

    /// An engine that is installed or on its way: app instances need nothing else from the platform.
    var hasStartedEngine: Bool {
        DevicePlatform.allCases.contains { engine(for: $0)?.hasStarted == true }
    }

    func progress(for platform: DevicePlatform) -> Progress? {
        progressFloors[platform]?.progress
    }

    /// Platforms whose setup job is running now (outcome not decided yet).
    var liveJobPlatforms: [DevicePlatform] {
        (snapshot?.platforms ?? []).filter { $0.job != nil && $0.job?.outcome == nil }.map(\.platform)
    }

    // MARK: Following

    /// Follows the daemon's `platformSetup` for the app's life. The client reconnects by itself.
    func startFollowing() {
        guard follow == nil, let service else { return }
        follow = Task { [weak self] in
            do {
                for try await observed in await service.observePlatformSetup() {
                    guard case let .value(snapshot) = observed else { continue }
                    guard let self else { return }
                    self.apply(snapshot)
                }
            } catch is CancellationError {
                DesktopLog.runtime.debug("Platform setup follow cancelled")
            } catch {
                DesktopLog.runtime.debug("Platform setup follow ended error=\(error: error)")
            }
            self?.follow = nil
        }
    }

    func apply(_ pushed: TrailPlatformSetupSnapshot) {
        let snapshot = separatingEngineJobs(pushed)
        for entry in snapshot.platforms {
            // No live job: nothing to keep. Between downloads of a live job the floor stays.
            guard let job = entry.job, job.outcome == nil else {
                progressFloors[entry.platform] = nil
                continue
            }
            let downloads = job.phase == .downloading || job.phase == .waitingNetwork || job.phase == .stalled
            guard downloads, let total = job.bytesTotal, total > 0, let done = job.bytesDone else { continue }
            let step = "\(job.id)#\(job.stepIndex ?? -1)"
            let fraction = min(1, max(0, Double(done) / Double(total)))
            if var floor = progressFloors[entry.platform], floor.step == step {
                floor.progress.bytesDone = max(floor.progress.bytesDone, done)
                floor.progress.fraction = max(floor.progress.fraction, fraction)
                progressFloors[entry.platform] = floor
            } else {
                progressFloors[entry.platform] = (step, Progress(bytesDone: done, fraction: fraction))
            }
        }
        self.snapshot = snapshot
    }

    /// A component's job says nothing about the platform's simulator or emulator, so it leaves the entry.
    private func separatingEngineJobs(_ pushed: TrailPlatformSetupSnapshot) -> TrailPlatformSetupSnapshot {
        var snapshot = pushed
        for index in snapshot.platforms.indices {
            let platform = snapshot.platforms[index].platform
            guard let job = snapshot.platforms[index].job, job.component == InstanceEngine.component else {
                engineJobs[platform] = nil
                continue
            }
            if case let .failed(failure)? = job.outcome, job.steps == [.remove],
               let running = engineJobs[platform], running.id == job.id, running.outcome == nil {
                showEngineNotice(
                    failure == .inUse ? "instance_engine.failed.remove.in_use" : "instance_engine.failed.remove",
                    for: platform
                )
            }
            engineJobs[platform] = job
            snapshot.platforms[index].job = nil
        }
        return snapshot
    }

    // MARK: Actions

    /// Starts the platform's plan. The click is the consent: `acceptedLicenses` are the ids the
    /// row showed. `components` narrows it (`getADB` is the one caller): same job path as the CLI's
    /// `--component` and the MCP's `components`.
    func start(_ platform: DevicePlatform, acceptedLicenses: [String], components: [String] = []) {
        guard let service else { return }
        clearNotice(platform)
        Task {
            do {
                try await service.startPlatformSetup(
                    platform: platform, acceptedLicenses: acceptedLicenses, components: components
                )
            } catch is CancellationError {
                DesktopLog.runtime.debug("Platform setup start cancelled platform=\(platform, privacy: .public)")
            } catch {
                DesktopLog.runtime.debug(
                    "Platform setup start failed platform=\(platform, privacy: .public) code=\(error: error)"
                )
                showNotice(Self.startFailureNotice(error), for: platform)
            }
        }
    }

    /// Gets adb alone (`platform-tools`) for a real Android device on a Mac without it: no emulator,
    /// system image or device. The click is the consent.
    func getADB(acceptedLicenses: [String]) {
        start(.android, acceptedLicenses: acceptedLicenses, components: ["platform-tools"])
    }

    /// A start refused because another setup (another model or build) already runs says so;
    /// anything else is the generic start failure.
    private static func startFailureNotice(_ error: any Error) -> LocalizedStringResource {
        if let error = error as? TrailClientError, error.code == .capabilityUnavailable,
           error.details.contains(where: { $0.key == "reason" && $0.value == "setup_already_running" })
        {
            return "platform_setup.error.already_running"
        }
        return "platform_setup.error.start"
    }

    /// Adds one more device of a model and system (New iPhone Simulator / New Android Emulator). The
    /// click is the consent; the job shows in the platform's setup row, a failure as its notice.
    func addDevice(
        platform: DevicePlatform,
        model: String,
        build: String? = nil,
        systemVersion: String?,
        name: String,
        acceptedLicenses: [String]
    ) {
        guard let service else { return }
        clearNotice(platform)
        Task {
            do {
                try await service.addPlatformDevice(
                    platform: platform,
                    model: model,
                    build: build,
                    systemVersion: systemVersion,
                    name: name,
                    acceptedLicenses: acceptedLicenses
                )
            } catch is CancellationError {
                DesktopLog.runtime.debug("Platform add device cancelled platform=\(platform, privacy: .public)")
            } catch {
                DesktopLog.runtime.debug(
                    "Platform add device failed platform=\(platform, privacy: .public) code=\(error: error)"
                )
                showNotice(Self.startFailureNotice(error), for: platform)
            }
        }
    }

    func cancel(_ platform: DevicePlatform) {
        guard let service else { return }
        clearNotice(platform)
        Task {
            do {
                try await service.cancelPlatformSetup(platform: platform)
            } catch is CancellationError {
                DesktopLog.runtime.debug("Platform setup cancel cancelled platform=\(platform, privacy: .public)")
            } catch {
                DesktopLog.runtime.debug(
                    "Platform setup cancel failed platform=\(platform, privacy: .public) code=\(error: error)"
                )
                showNotice("platform_setup.error.cancel", for: platform)
            }
        }
    }

    // MARK: App instance engine

    /// Installs or updates the engine. Accepting the license it showed is the consent.
    func installEngine(_ platform: DevicePlatform) {
        guard let service, let license = engine(for: platform)?.distribution?.licenseID else { return }
        changeEngine(platform, action: "install", failure: Self.startFailureNotice) {
            try await service.startPlatformSetup(
                platform: platform, acceptedLicenses: [license], components: [InstanceEngine.component]
            )
        }
    }

    func removeEngine(_ platform: DevicePlatform) {
        guard let service else { return }
        changeEngine(platform, action: "remove", failure: Self.startFailureNotice) {
            try await service.removePlatformComponent(platform: platform, component: InstanceEngine.component)
        }
    }

    func cancelEngine(_ platform: DevicePlatform) {
        guard let service else { return }
        changeEngine(platform, action: "cancel", failure: { _ in "platform_setup.error.cancel" }) {
            try await service.cancelPlatformSetup(platform: platform)
        }
    }

    private func changeEngine(
        _ platform: DevicePlatform, action: StaticString, failure: @escaping (any Error) -> LocalizedStringResource,
        _ change: @escaping () async throws -> Void
    ) {
        engineNoticeTasks[platform]?.cancel()
        engineNotices[platform] = nil
        Task {
            do {
                try await change()
            } catch is CancellationError {
                DesktopLog.runtime.debug("App instance engine \(action, privacy: .public) cancelled")
            } catch {
                DesktopLog.runtime.debug(
                    "App instance engine \(action, privacy: .public) failed platform=\(platform, privacy: .public) code=\(error: error)"
                )
                showEngineNotice(failure(error), for: platform)
            }
        }
    }

    /// Asks the daemon to detect again (the app became active): the answer arrives on the topic.
    func detect() {
        guard let service else { return }
        Task {
            do {
                try await service.detectPlatformSetup()
            } catch is CancellationError {
                DesktopLog.runtime.debug("Platform setup detect cancelled")
            } catch {
                DesktopLog.runtime.debug("Platform setup detect failed code=\(error: error)")
            }
        }
    }

    /// Reads a license text for the Read sheet (cached; a failure is shown by the sheet).
    func readLicense(platform: DevicePlatform, id: String) async {
        guard let service, licenseTexts[id] == nil else { return }
        licenseFailures.remove(id)
        do {
            licenseTexts[id] = try await service.platformSetupLicenseText(platform: platform, id: id)
        } catch is CancellationError {
            DesktopLog.runtime.debug("License read cancelled id=\(id, privacy: .private)")
        } catch {
            DesktopLog.runtime.debug("License read failed id=\(id, privacy: .private) code=\(error: error)")
            licenseFailures.insert(id)
        }
    }

    // MARK: Notices

    private func showNotice(_ notice: LocalizedStringResource, for platform: DevicePlatform) {
        notices[platform] = notice
        noticeTasks[platform]?.cancel()
        noticeTasks[platform] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.notices[platform] = nil
        }
    }

    private func showEngineNotice(_ notice: LocalizedStringResource, for platform: DevicePlatform) {
        engineNotices[platform] = notice
        engineNoticeTasks[platform]?.cancel()
        engineNoticeTasks[platform] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.engineNotices[platform] = nil
        }
    }

    private func clearNotice(_ platform: DevicePlatform) {
        noticeTasks[platform]?.cancel()
        noticeTasks[platform] = nil
        notices[platform] = nil
    }
}
