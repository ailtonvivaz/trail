import Foundation
import TrailLogging
import TrailRuntime

/// The application operations of a physical iPhone (design C), pure over `IOSDeviceServices`: the connection
/// delegates to it the way `AndroidDeviceSessionConnection` delegates to its provider, and it is tested with the
/// scripted fake.
///
/// Policy that lives here:
/// - terminate, uninstall and reset only the app under test (or one Trail installed itself).
/// - uninstall and reset need a confirmation (an App Store or TestFlight app does not come back
///   through Trail).
/// - reset reinstalls the artifact Trail installed and remembered; without one, `requires_local_artifact`.
/// - clear data and export have no channel on a physical iPhone (`physical_unsupported`).
/// - Install checks the artifact on the Mac first (`ProvisioningPrecheck`). With Xcode on the Mac it installs through
///   CoreDevice (`IOSDeviceHostInstalling`, `devicectl`) from the first attempt; without it, through the device
///   services. The route is never switched after a failure: the first one may have reached the device. The
///   device's own refusal is mapped by `IOSDeviceFailureMapper`, the host tool's by
///   `IOSDeviceHostInstallFailureMapper`.
/// Nothing here unlocks the device or signs anything.
public final class IOSDeviceApplicationProvider: Sendable {
    static let logger = TrailLogger(.ios, "device-applications")

    /// The side, in points, of the icon asked of the device.
    static let iconSide = 180
    /// After SIGTERM, how many times the process list is read before SIGKILL, and the wait between reads.
    static let terminationChecks = 4

    private let services: any IOSDeviceServices
    private let hostInstaller: (any IOSDeviceHostInstalling)?
    private let deviceID: DeviceID
    private let udid: String
    private let precheck: ProvisioningPrecheck
    private let policy: IOSDeviceApplicationPolicy
    private let book: IOSDeviceInstalledArtifactBook
    private let pause: @Sendable (Duration) async throws -> Void
    private let readArtifact: @Sendable (URL) throws -> IOSDeviceArtifactInfo
    private let slowLink: IOSDeviceSlowLinkTracker?
    private let generationAlive: @Sendable () -> Bool

    public init(
        services: any IOSDeviceServices,
        deviceID: DeviceID,
        udid: String,
        policy: IOSDeviceApplicationPolicy = .failClosed,
        precheck: ProvisioningPrecheck = ProvisioningPrecheck(),
        book: IOSDeviceInstalledArtifactBook = IOSDeviceInstalledArtifactBook(),
        pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        readArtifact: @escaping @Sendable (URL) throws -> IOSDeviceArtifactInfo = IOSDeviceArtifactReader.read(at:),
        slowLink: IOSDeviceSlowLinkTracker? = nil,
        generationAlive: @escaping @Sendable () -> Bool = { true },
        hostInstaller: (any IOSDeviceHostInstalling)? = nil
    ) {
        self.services = services
        self.hostInstaller = hostInstaller
        self.deviceID = deviceID
        self.udid = udid
        self.policy = policy
        self.precheck = precheck
        self.book = book
        self.pause = pause
        self.readArtifact = readArtifact
        self.slowLink = slowLink
        self.generationAlive = generationAlive
    }

    // MARK: Read

    public func listInstalledApplications() async throws -> [InstalledApplication] {
        // Only what the Home Screen shows: hidden system services (≈200 on iOS 27, some without a name) cannot
        // be opened and only clutter the list. Lookups by identifier below still include them.
        let apps = try await call(.read) { try await self.services.installedApps(includeHidden: false) }
        var listed: [InstalledApplication] = []
        for app in apps {
            do {
                listed.append(try IOSDeviceApplicationMapper.installedApplication(app))
            } catch {
                // An entry without an identifier cannot be addressed; the rest of the list is still good.
                Self.logger.debug(
                    "physical device app entry skipped",
                    ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                )
            }
        }
        return listed
    }

    public func applicationIcon(_ applicationID: String) async throws -> ApplicationIcon {
        let icon: IOSDeviceAppIcon
        do {
            icon = try await call(.read) {
                try await self.services.appIcon(bundleIdentifier: applicationID, side: Self.iconSide)
            }
        } catch let error as TrailError where error.code == .capabilityUnavailable {
            try await throwNotInstalledIfAbsent(applicationID)
            throw error
        }
        // A generic icon the device drew for an app with none is not the app's art.
        guard !icon.isPlaceholder else {
            return try ApplicationIcon(applicationID: applicationID, unavailable: .iconNotDeclared)
        }
        return try ApplicationIcon(applicationID: applicationID, mediaType: "image/png", data: icon.png)
    }

    public func applicationDetails(_ applicationID: String, includeDataSize: Bool) async throws -> ApplicationDetails {
        let details: IOSDeviceAppDetails
        do {
            details = try await call(.read) { try await self.services.appDetails(bundleIdentifier: applicationID) }
        } catch let error as TrailError where error.code == .capabilityUnavailable {
            try await throwNotInstalledIfAbsent(applicationID)
            throw error
        }
        let installed = try await listInstalledApplications().first { $0.applicationID == applicationID }
            ?? InstalledApplication(
                applicationID: applicationID,
                name: details.name ?? applicationID,
                isSystem: details.applicationType == "System",
                bundlePath: details.path,
                version: details.version,
                build: details.bundleVersion
            )
        return IOSDeviceApplicationMapper.details(details, installed: installed, includeDataSize: includeDataSize)
    }

    // MARK: Lifecycle

    /// Opens the app, or brings it to the front when it runs (`relaunch` ends the running one first). Any app may
    /// be launched.
    /// Returns the process the device answered with (its pid goes straight to the crash watch, with no process-list
    /// reading).
    @discardableResult
    public func launchApplication(
        _ applicationID: String,
        options: ApplicationLaunchOptions
    ) async throws -> IOSDeviceLaunchedProcess {
        try await launch(applicationID, arguments: options.arguments, terminateExisting: options.relaunch)
    }

    @discardableResult
    public func activateApplication(_ applicationID: String) async throws -> IOSDeviceLaunchedProcess {
        try await launch(applicationID, arguments: [], terminateExisting: false)
    }

    private func launch(
        _ applicationID: String,
        arguments: [String],
        terminateExisting: Bool
    ) async throws -> IOSDeviceLaunchedProcess {
        if terminateExisting { await policy.willTerminate(applicationID) }
        do {
            return try await call(.change) {
                try await self.services.launchApp(
                    bundleIdentifier: applicationID,
                    arguments: arguments,
                    environment: [:],
                    terminateExisting: terminateExisting
                )
            }
        } catch let error as TrailError where error.code == .capabilityUnavailable {
            try await throwNotInstalledIfAbsent(applicationID)
            throw error
        }
    }

    /// Only the app under test. SIGTERM first, SIGKILL when the process is still there after a few reads of
    /// the process list. An app that is not running is already terminated.
    public func terminateApplication(_ applicationID: String) async throws {
        try await requireUnderTest(applicationID, operation: "terminate")
        guard let path = try await bundlePath(of: applicationID) else {
            throw notInstalled(applicationID)
        }
        let running = try await processes(in: path)
        guard !running.isEmpty else { return }
        await policy.willTerminate(applicationID)
        for pid in running {
            _ = try await call(.change) { try await self.services.signalProcess(pid: pid, signal: .terminate) }
        }
        for check in 0..<Self.terminationChecks {
            try await pause(.milliseconds(250 << min(check, 2)))
            if try await processes(in: path).isEmpty { return }
        }
        for pid in try await processes(in: path) {
            _ = try await call(.change) { try await self.services.signalProcess(pid: pid, signal: .kill) }
        }
    }

    // MARK: Install, uninstall, reset

    /// Checks the artifact on the Mac, installs it and remembers it for reset. Returns the bundle identifier the
    /// artifact declares.
    public func installApplication(at bundleURL: URL) async throws -> String? {
        let info = try readArtifact(bundleURL)
        switch precheck.evaluate(info.artifact, deviceUDID: udid) {
        case let .refused(diagnostic):
            throw Self.refusal(diagnostic)
        case let .allowed(_, warning):
            if let warning {
                Self.logger.debug(
                    "physical device install precheck warning",
                    ["device": .id(udid), "code": .private(warning.code)]
                )
            }
        }
        try await install(bundleURL)
        if let bundleIdentifier = info.bundleIdentifier {
            book.remember(bundleIdentifier, url: bundleURL, sha256: info.sha256)
        }
        return info.bundleIdentifier
    }

    /// The one step that puts the artifact on the device: CoreDevice through the host's `devicectl` when it is there,
    /// the device services otherwise. A failure ends the install; the other route is never tried after it.
    private func install(_ bundleURL: URL) async throws {
        if let hostInstaller {
            let result: IOSDeviceHostInstallResult
            do {
                result = try await hostInstaller.install(at: bundleURL, deviceUDID: udid)
            } catch let interruption as IOSDeviceHostInstallInterruption {
                Self.logger.debug(
                    "physical device host install interrupted",
                    ["device": .id(udid), "interruption": .private(String(describing: interruption))]
                )
                throw IOSDeviceHostInstallFailureMapper.interruption(interruption, deviceID: deviceID)
            } catch is CancellationError {
                // Cancelled before the command started: nothing reached the device.
                throw CancellationError()
            } catch {
                Self.logger.debug(
                    "physical device host install could not run",
                    ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                )
                throw IOSDeviceFailureContainment.map(error, kind: .install, deviceID: deviceID)
            }
            switch result {
            case .installed:
                slowLink?.recordSuccess()
                return
            case let .failed(failure):
                let error = IOSDeviceHostInstallFailureMapper.trailError(failure, deviceID: deviceID)
                Self.logger.debug(
                    "physical device host install failed",
                    [
                        "device": .id(udid),
                        "termination": .private(failure.termination),
                        "reason": .private(error.details.first { $0.key == "reason" }?.value ?? ""),
                        "stderr": .private(failure.standardError),
                    ]
                )
                throw error
            case .unavailable:
                break
            }
        }
        do {
            try await call(.install) { try await self.services.installApp(at: bundleURL) }
        } catch let error as TrailError {
            throw Self.suggestingXcode(error)
        }
    }

    /// A failure of the device-services install says that Xcode on the Mac makes Trail install through CoreDevice.
    /// Only the generic failures get it: a signature or profile diagnostic has its own fix.
    static func suggestingXcode(_ error: TrailError) -> TrailError {
        let reason = error.details.first { $0.key == "reason" }?.value
        let generic = reason == IOSDeviceFailureContainment.serviceLinkLostReason
            || reason == IOSDeviceFailureContainment.deviceRefusedReason
        guard generic else { return error }
        let hint = " Installing through the device's own services can fail where Xcode's installer works: with "
            + "Xcode installed on this Mac, Trail installs through it. Install Xcode and retry."
        return TrailError(
            code: error.code,
            message: error.message + hint,
            retryable: error.retryable,
            details: error.details,
            causes: error.causes
        )
    }

    /// Confirmation and app-under-test rules.
    public func uninstallApplication(_ applicationID: String) async throws {
        try await requireUnderTest(applicationID, operation: "uninstall")
        try await policy.confirm(ConfirmationRequest(
            effect: .applicationUninstall,
            subject: applicationID,
            summary: "Uninstalls \(applicationID) from this iPhone, with its data. An App Store or TestFlight "
                + "app does not come back through Trail."
        ))
        try await removeApplication(applicationID)
        book.forget(applicationID)
    }

    /// Uninstall, then install again the artifact Trail installed. The app is not opened.
    public func resetApplication(_ applicationID: String) async throws {
        try await requireUnderTest(applicationID, operation: "reset")
        guard let entry = book.entry(for: applicationID), artifactIsIntact(entry) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail has no installed artifact of \(applicationID) to reset it from. Install the build "
                    + "through Trail first.",
                details: [
                    .init(key: "reason", value: PhysicalDeviceDiagnostic.requiresLocalArtifact.rawValue),
                    .init(key: "applicationId", value: applicationID),
                ]
            )
        }
        try await policy.confirm(ConfirmationRequest(
            effect: .applicationReset,
            subject: applicationID,
            summary: "Resets \(applicationID): uninstalls it with its data and installs the build Trail installed."
        ))
        await policy.willTerminate(applicationID)
        try await removeApplication(applicationID)
        _ = try await installApplication(at: entry.url)
    }

    // MARK: Not offered on a physical device and pending

    public func clearApplicationData(_ applicationID: String) async throws {
        throw Self.physicalUnsupported(capability: "clearApplicationData")
    }

    public func exportApplication(_ applicationID: String, to directory: URL) async throws -> [URL] {
        throw Self.physicalUnsupported(capability: "exportApplication")
    }

    /// Opens `url` in `applicationID`, in Safari for http(s), or in the app that declares its scheme.
    /// The URL may carry data: it is never logged.
    public func openURL(_ url: URL, applicationID: String? = nil) async throws {
        let bundle = try await IOSDeviceOpenURL.bundleIdentifier(for: url, application: applicationID) {
            try await self.call(.read) { try await self.services.installedApps(includeHidden: false) }
        }
        guard let invoker = IOSDeviceSharedReads.base(of: services) as? any IOSCoreDeviceInvoking else {
            throw Self.physicalUnsupported(capability: "openURL")
        }
        let input = try IOSDeviceOpenURL.input(bundleIdentifier: bundle, url: url)
        _ = try await call(.change) {
            try await invoker.invoke(
                service: IOSDeviceOpenURL.service, feature: IOSDeviceOpenURL.feature, action: nil, input: input
            )
        }
    }

    // MARK: Plumbing

    private func removeApplication(_ applicationID: String) async throws {
        try await call(.change) { try await self.services.uninstallApp(bundleIdentifier: applicationID) }
        // The device answers neither success nor failure: the list is the confirmation.
        let remaining = try await call(.read) { try await self.services.installedApps(includeHidden: true) }
        if remaining.contains(where: { $0.bundleIdentifier == applicationID }) {
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "The device did not remove \(applicationID).",
                details: [.init(key: "applicationId", value: applicationID)]
            )
        }
    }

    private func artifactIsIntact(_ entry: IOSDeviceInstalledArtifactBook.Entry) -> Bool {
        guard FileManager.default.fileExists(atPath: entry.url.path) else { return false }
        guard let expected = entry.sha256 else { return true }
        // A rebuilt `.ipa` at the same path is another build: the reset would not restore what was tested.
        do {
            return try readArtifact(entry.url).sha256 == expected
        } catch {
            Self.logger.debug(
                "physical device remembered artifact unreadable",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
            return false
        }
    }

    private func requireUnderTest(_ applicationID: String, operation: String) async throws {
        if book.contains(applicationID) { return }
        guard await policy.isUnderTest(applicationID) else {
            throw TrailError(
                code: .forbidden,
                message: "Trail only changes the app under test on a physical iPhone, and \(applicationID) is not "
                    + "it. Select it as the application first.",
                details: [
                    .init(key: "reason", value: "outside_app_under_test"),
                    .init(key: "operation", value: operation),
                    .init(key: "applicationId", value: applicationID),
                ]
            )
        }
    }

    private func bundlePath(of applicationID: String) async throws -> String? {
        let apps = try await call(.read) { try await self.services.installedApps(includeHidden: true) }
        return apps.first { $0.bundleIdentifier == applicationID }?.path
    }

    /// The pids of the processes running from the app bundle at `path`.
    private func processes(in path: String) async throws -> [UInt32] {
        let all = try await call(.read) { try await self.services.runningProcesses() }
        return all
            .filter { IOSDeviceApplicationMapper.isProcess(executable: $0.executable, inBundleAt: path) }
            .map(\.pid)
    }

    /// After a device refusal of an operation on `applicationID`: say it is not installed when it is not.
    private func throwNotInstalledIfAbsent(_ applicationID: String) async throws {
        let apps: [IOSDeviceInstalledApp]
        do {
            apps = try await services.installedApps(includeHidden: true)
        } catch {
            Self.logger.debug(
                "physical device app list failed while explaining a refusal",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
            return
        }
        if !apps.contains(where: { $0.bundleIdentifier == applicationID }) {
            throw notInstalled(applicationID)
        }
    }

    private func notInstalled(_ applicationID: String) -> TrailError {
        TrailError(
            code: .applicationNotInstalled,
            message: "\(applicationID) is not installed on this iPhone.",
            details: [.init(key: "applicationId", value: applicationID)]
        )
    }

    // MARK: Errors

    typealias Kind = IOSDeviceCallKind

    /// Runs a device call and tells its failure as a `TrailError` (`IOSDeviceFailureContainment`).
    private func call<Value: Sendable>(_ kind: Kind, _ body: @Sendable () async throws -> Value) async throws -> Value {
        do {
            let value = try await body()
            slowLink?.recordSuccess()
            return value
        } catch let failure as IOSDeviceServiceFailure {
            Self.logger.debug(
                "physical device application call failed",
                ["device": .id(udid), "kind": .private(String(describing: kind)), "error": .error(failure)]
            )
            throw IOSDeviceFailureContainment.trailError(
                failure, kind: kind, deviceID: deviceID, generationAlive: generationAlive(), slowLink: slowLink
            )
        }
    }

    /// An artifact or an app the device or the host cannot accept, with the diagnostic's code as `reason`.
    static func refusal(_ diagnostic: SafeDiagnostic) -> TrailError {
        var details = [TrailErrorDetail(key: "reason", value: diagnostic.code)]
        details += diagnostic.fields.map { TrailErrorDetail(key: $0.key, value: $0.value) }
        return TrailError(code: .invalidArgument, message: diagnostic.message, details: details)
    }

    static func physicalUnsupported(capability: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "A physical iPhone offers no channel for this capability.",
            details: [
                .init(key: "reason", value: PhysicalDeviceDiagnostic.physicalUnsupported.rawValue),
                .init(key: "capability", value: capability),
            ]
        )
    }
}
