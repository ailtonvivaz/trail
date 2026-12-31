import Foundation
import TrailInstallation
import TrailLogging

/// The operations only the Mac's own daemon carries (and, from the shared client's point of view, the
/// Mac-only ones): everything beyond the shared core in `TrailClient.swift`. They reach the daemon through
/// the full wire of `hostServices`; a client of a remote daemon has none and fails `capability_unavailable`.
extension TrailClient {
    /// Requests shutdown only when a verified daemon already exists. It never starts one.
    /// `nil` means there was no live registered daemon to stop.
    public func shutdownDaemon() async throws -> DaemonShutdownResult? {
        try await withExistingHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).shutdown()
        }
    }

    /// Release only the local daemon this client was using, and only if the daemon can
    /// atomically accept an idle shutdown. An absent or replaced daemon is left alone.
    public func retireDaemonIfIdle(bootID: String) async throws -> Bool {
        try await retireDaemonIfIdle(bootID: bootID) { endpoint in
            try await SystemClientDaemonReplacer().requestRetirement(
                endpoint: endpoint, timeoutNanoseconds: 2_000_000_000
            )
        }
    }

    func retireDaemonIfIdle(
        bootID: String, request: @Sendable (DaemonEndpoint) async throws -> Void
    ) async throws -> Bool {
        try await withExistingHostEndpoint { _, endpoint in
            // Also applies to a token refresh. The registry can change between requests.
            guard !bootID.isEmpty, endpoint.daemonBootID == bootID else { return false }
            try await request(endpoint)
            return true
        } ?? false
    }

    /// Most devices shut down at once: each one saves its own state first, so a few in parallel
    /// are faster than one by one, and the host is not flooded by many.
    static let maximumConcurrentDeviceShutdowns = 3

    /// Stops the running daemon after shutting down every started simulator and emulator it sees:
    /// `trail daemon stop --shutdown-devices` and the Desktop's Quit Trail Completely with its checkbox.
    /// Physical devices stay on: Trail never stops real hardware, so they neither get a stop nor
    /// block the shutdown. Never starts a daemon (`nil`: none was running).
    ///
    /// Devices shut down in parallel (a few at a time). A failed one is tried once more; a device that
    /// turns out off afterwards counts as shut down. When some still fail, every other device has
    /// been given its turn, the daemon stays up (nothing reads as stopped that is not) and the error
    /// names them: `hostTransportUnavailable` with one `failedDevice` detail (the device's name) and
    /// one `failedDeviceId` detail per device. `onProgress` receives the names still shutting down.
    public func shutdownDaemonAndDevices(
        onProgress: (@Sendable (_ shuttingDown: [String]) -> Void)? = nil
    ) async throws -> DaemonShutdownResult? {
        guard case .running = await daemonStatus() else { return nil }
        let started = try await devices().devices.filter {
            $0.observedState == .started && $0.environment != .physical
        }
        let failures = await shutDown(started, onProgress: onProgress)
        try Task.checkCancellation()
        guard failures.isEmpty else { throw Self.devicesShutdownError(failures) }
        return try await shutdownDaemon()
    }

    private static let shutdownLogger = TrailLogger(.client, "device-shutdown")

    private struct DeviceShutdownFailure: Sendable {
        let deviceID: String
        let name: String
    }

    private func shutDown(
        _ devices: [DeviceDescriptor],
        onProgress: (@Sendable ([String]) -> Void)?
    ) async -> [DeviceShutdownFailure] {
        let pending = DeviceShutdownProgress(names: [], report: onProgress)
        var failures: [DeviceShutdownFailure] = []
        await withTaskGroup(of: DeviceShutdownFailure?.self) { group in
            var remaining = devices[...]
            func addNext() {
                guard let device = remaining.popFirst() else { return }
                group.addTask { [self] in
                    await pending.began(device.name)
                    let failure = await shutDownOnce(device)
                    await pending.finished(device.name)
                    return failure
                }
            }
            for _ in 0..<Self.maximumConcurrentDeviceShutdowns { addNext() }
            while let result = await group.next() {
                if let result { failures.append(result) }
                addNext()
            }
        }
        return failures
    }

    /// One device: stop it, once more when that failed, then trust what the device reports.
    private func shutDownOnce(_ device: DeviceDescriptor) async -> DeviceShutdownFailure? {
        for attempt in 1...2 {
            do {
                _ = try await withEnsuredWire { wire in
                    try await wire.stopDevice(deviceID: device.deviceID)
                }
                return nil
            } catch {
                Self.shutdownLogger.warning(
                    "Device shutdown failed",
                    ["device": .id(device.deviceID), "attempt": .public(attempt), "error": .error(error)]
                )
                if error is CancellationError { break }
            }
        }
        if let list = try? await devices(),
           let now = list.devices.first(where: { $0.deviceID == device.deviceID }),
           now.observedState == .stopped
        {
            return nil
        }
        return DeviceShutdownFailure(deviceID: device.deviceID, name: device.name)
    }

    private static func devicesShutdownError(_ failures: [DeviceShutdownFailure]) -> TrailClientError {
        let failures = failures.sorted { $0.name < $1.name }
        let names = failures.map(\.name).joined(separator: ", ")
        return TrailClientError(
            code: .hostTransportUnavailable,
            message: "These devices did not shut down, so the Trail daemon is still running: \(names).",
            retryable: true,
            details: failures.flatMap {
                [
                    TrailErrorDetail(key: "failedDevice", value: $0.name),
                    TrailErrorDetail(key: "failedDeviceId", value: $0.deviceID),
                ]
            }
        )
    }

    public func devices() async throws -> DeviceList {
        try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).devices()
        }
    }

    /// `hostReadiness` from the daemon already running, or `nil`: it never starts one.
    func existingDaemonHostReadiness() async throws -> HostReadinessReport? {
        try await withExistingHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).hostReadiness()
        }
    }

    /// `devices` from the daemon already running, or `nil`: it never starts one.
    func existingDaemonDevices() async throws -> DeviceList? {
        try await withExistingHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).devices()
        }
    }

    /// Runs bounded, read-only provider Doctor probes through the daemon.
    public func hostReadiness() async throws -> HostReadinessReport {
        try await withEnsuredHostWire { wire in
            try await wire.hostReadiness()
        }
    }

    /// Prepare a connected iPhone on explicit request and reconnect its Session.
    public func prepareDevice(deviceID: String, confirm: Bool) async throws -> DevicePrepareReceipt {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.prepareDevice(deviceID: deviceID, confirm: confirm)
        }
    }

    /// Removes a physical device from what Trail remembers. Irreversible: the
    /// device is remembered again the next time it is connected. Refused for a virtual device
    /// (`invalid_argument`) and while this Trail uses the device (`device_in_use_by_this_trail`).
    public func forgetDevice(deviceID: String) async throws -> DeviceForgetReceipt {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.forgetDevice(deviceID: deviceID)
        }
    }

    /// Turns a virtual device off when it is on, then deletes it from the host. Irreversible.
    /// Refused for a physical device (`invalid_argument`), while another Trail holds the device
    /// (`device_in_use`) and while an agent or command works on it (`device_in_use_by_this_trail`).
    public func deleteDevice(deviceID: String) async throws -> DeviceDeleteReceipt {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.deleteDevice(deviceID: deviceID)
        }
    }

    public func sessions() async throws -> SessionList {
        try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).sessions()
        }
    }

    public func probeSession(deviceID: String) async throws -> SessionProbeResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).probeSession(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// The screen the device keeps out of every capture now (Android `FLAG_SECURE`: the lock
    /// screen's PIN entry, the fingerprint prompt, an app's secure window), or nil when nothing
    /// is protected. Always nil on iOS Simulator.
    public func protectedScreen(deviceID: String) async throws -> ProtectedScreen? {
        try await protectedScreenResult(deviceID: deviceID).protectedScreen
    }

    /// `protectedScreen(deviceID:)` with the Session identity and response metadata.
    public func protectedScreenResult(deviceID: String) async throws -> ProtectedScreenResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).protectedScreen(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// The device's own "rotate automatically" setting: whether the guest follows
    /// its sensor, whether Trail changed it and the turns it is locked at. Only a physical Android
    /// device has one; any other device fails `capability_unavailable`. Watch it live with
    /// `TrailObservationTopic.deviceRotationLock(deviceID:)`.
    public func deviceRotationLock(deviceID: String) async throws -> DeviceRotationLockResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).deviceRotationLock(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// Holds the device in `orientation` (portrait, portraitUpsideDown, landscapeLeft or
    /// landscapeRight), foldable or not.
    public func changeDeviceOrientation(
        deviceID: String,
        orientation: DevicePhysicalOrientation
    ) async throws -> DeviceOrientationChangeResult {
        try validateOperationIdentity(deviceID: deviceID)
        guard [.portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight].contains(orientation) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A device can be held only portrait, portraitUpsideDown, landscapeLeft or landscapeRight."
            )
        }
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).changeDeviceOrientation(
                deviceID: deviceID,
                orientation: orientation,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// Captures the device into the gallery: an image is saved at once, a video starts recording
    /// until `stopCapture`.
    /// `applicationID`: the app it is of, when the caller knows (else the daemon keeps the
    /// focused one).
    /// `deviceSound`: a video only; true records the device's sound for this video, false records none, nil
    /// follows the capture settings. A started video comes back with `soundAdvice` when its sound deserves a note.
    public func startCapture(
        deviceID: String,
        kind: CaptureKind,
        applicationID: String? = nil,
        deviceSound: Bool? = nil,
        fullPage: Bool = false
    ) async throws -> CaptureResult {
        try validateOperationIdentity(deviceID: deviceID)
        if let applicationID { try validateApplicationIdentity(applicationID) }
        let result = try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).startCapture(
                deviceID: deviceID,
                kind: kind,
                applicationID: applicationID,
                deviceSound: kind == .video ? deviceSound : nil,
                fullPage: fullPage,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
        guard kind == .video else { return result }
        return result.with(soundAdvice: await startSoundAdvice(deviceID: deviceID, override: deviceSound))
    }

    /// A video's sound is only known when it stops, so the note at the start follows what was asked for:
    /// the per-video choice, else the capture settings. Sound not asked for with the screen reader on: say
    /// how to keep its speech.
    private func startSoundAdvice(deviceID: String, override: Bool?) async -> [CaptureSoundAdvice] {
        do {
            // The note is a courtesy: both reads together get a short bound, and the capture goes on without it.
            return try await withTaskDeadline(Self.soundAdviceTimeout, reason: "capture_sound_note_timed_out") {
                let asked: Bool
                if let override {
                    asked = override
                } else {
                    asked = try await self.captureSettings().recordsDeviceSound
                }
                guard !asked else { return [] }
                let reader = try await self.screenReaderState(deviceID: deviceID).state
                return reader.enabled
                    ? [CaptureSoundAdvice(kind: .screenReaderSpeechNotRecorded, reader: reader.displayName)]
                    : []
            }
        } catch {
            Self.captureSoundLogger.debug(
                "Sound note at video start not decided",
                ["error.type": .type(of: error), "error": .private(error)]
            )
            return []
        }
    }

    /// How long the start note may take to read the settings and the screen reader.
    private static let soundAdviceTimeout: Duration = .milliseconds(1_500)

    /// At the stop: why the sound is missing when the person can act on it.
    private static func stopSoundAdvice(for sound: CaptureVideoSound?) -> [CaptureSoundAdvice] {
        guard case .unavailable(let reason)? = sound else { return [] }
        switch reason {
        case "permission_denied": return [CaptureSoundAdvice(kind: .systemAudioPermissionDenied)]
        case "sound_setting_off": return [CaptureSoundAdvice(kind: .soundSettingOff)]
        default: return []
        }
    }

    private static let captureSoundLogger = TrailLogger(.client, "capture-sound")

    /// Stops a video and closes its files; a stopped one comes back as it is.
    public func stopCapture(captureID: String) async throws -> CaptureResult {
        try validateCaptureID(captureID)
        let result = try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).stopCapture(captureID: captureID)
        }
        let advice = Self.stopSoundAdvice(for: result.capture.video?.sound)
        return advice.isEmpty ? result : result.with(soundAdvice: advice)
    }

    /// The 3D views drawn of a foldable device: the last is kept for its next image, and they go
    /// on a video recording on it. Returns how many were taken.
    public func appendCaptureViews(deviceID: String, views: [CaptureView]) async throws -> Int {
        try validateOperationIdentity(deviceID: deviceID)
        guard !views.isEmpty else { return 0 }
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).appendCaptureViews(deviceID: deviceID, views: views)
        }
    }

    /// Exports a Capture beside the gallery (never into its package), named after it: an image as
    /// PNG, a video as MP4.
    public func exportCapture(_ reference: CaptureReference, options: CaptureExportOptions = .init()) async throws -> CaptureExportResult {
        try validateCaptureReference(reference)
        var prepared = options
        if prepared.exportID == nil { prepared.exportID = UUID().uuidString }
        let request = prepared
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).exportCapture(reference, options: request)
        }
    }

    /// Exports a Capture of the gallery.
    public func exportCapture(captureID: String, options: CaptureExportOptions = .init()) async throws -> CaptureExportResult {
        try await exportCapture(.id(captureID), options: options)
    }

    /// One Capture, from the gallery or a package anywhere on the daemon's host.
    public func readCapture(_ reference: CaptureReference) async throws -> CaptureResult {
        try validateCaptureReference(reference)
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).readCapture(reference)
        }
    }

    /// Copies a `.trailcapture` package into the gallery, keeping its id.
    public func importCapture(path: String) async throws -> CaptureImportResult {
        try validateCaptureReference(.path(path))
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).importCapture(path: path)
        }
    }

    /// Deletes Captures and their files.
    public func deleteCaptures(captureIDs: [String]) async throws -> CaptureDeleteResult {
        for captureID in captureIDs { try validateCaptureID(captureID) }
        guard !captureIDs.isEmpty else {
            throw TrailClientError(code: .invalidArgument, message: "At least one Capture id is required.")
        }
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).deleteCaptures(captureIDs: captureIDs)
        }
    }

    /// Every Capture in the gallery, newest first, optionally one device's or one kind.
    public func listCaptures(deviceID: String? = nil, kind: CaptureKind? = nil) async throws -> CaptureListResult {
        if let deviceID { try validateOperationIdentity(deviceID: deviceID) }
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).listCaptures(deviceID: deviceID, kind: kind)
        }
    }

    // MARK: Crashes

    /// The crash collection, newest first: the user's apps unless `includeSystem`.
    public func listCrashes(_ query: CrashListQuery = .init()) async throws -> CrashListResult {
        if let deviceID = query.deviceID { try validateOperationIdentity(deviceID: deviceID) }
        if let limit = query.limit, !(1...1_000).contains(limit) {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A crash listing limit is between 1 and 1000.",
                details: [.init(key: "limit", value: String(limit))]
            )
        }
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).listCrashes(query)
        }
    }

    /// One crash by id or unique id prefix. `wait` lets a provisional crash wait up to 30 s for its
    /// system report; what there is at the deadline comes back, its completeness saying which.
    public func readCrash(
        _ reference: String,
        detail: CrashDetail = .summary,
        wait: Duration? = nil
    ) async throws -> CrashReadResult {
        try validateCrashReference(reference)
        let milliseconds = try wait.map { try Self.crashWaitMilliseconds($0) }
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).readCrash(reference, detail: detail, waitMilliseconds: milliseconds)
        }
    }

    /// Copies the crash's `crash.json` and raw sources into a new folder inside `directory`
    /// (absolute, on the daemon's host).
    public func exportCrash(_ reference: String, directory: String) async throws -> CrashExportResult {
        try validateCrashReference(reference)
        guard directory.hasPrefix("/") else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The export folder must be an absolute path.",
                details: [.init(key: "directory", value: directory)]
            )
        }
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).exportCrash(reference, directory: directory)
        }
    }

    public func deleteCrashes(_ deletion: CrashDeletion) async throws -> CrashDeleteResult {
        switch deletion {
        case let .ids(ids):
            guard !ids.isEmpty else {
                throw TrailClientError(code: .invalidArgument, message: "At least one crash id is required.")
            }
            for id in ids { try validateCrashReference(id) }
        case let .matching(deviceID, _, _):
            if let deviceID { try validateOperationIdentity(deviceID: deviceID) }
        }
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).deleteCrashes(deletion)
        }
    }

    static func crashWaitMilliseconds(_ wait: Duration) throws -> Int {
        let components = wait.components
        let milliseconds = components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
        guard (0...30_000).contains(milliseconds) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A crash read waits at most 30 seconds.",
                details: [.init(key: "waitMilliseconds", value: String(milliseconds))]
            )
        }
        return Int(milliseconds)
    }

    private func validateCrashReference(_ reference: String) throws {
        guard !reference.isEmpty else {
            throw TrailClientError(code: .invalidArgument, message: "A crash id is required.")
        }
    }

    private func validateCaptureReference(_ reference: CaptureReference) throws {
        switch reference {
        case let .id(captureID):
            try validateCaptureID(captureID)
        case let .path(path):
            guard path.hasPrefix("/") else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "A Capture path must be absolute.",
                    details: [.init(key: "path", value: path)]
                )
            }
        }
    }

    private func validateCaptureID(_ captureID: String) throws {
        guard !captureID.isEmpty else {
            throw TrailClientError(code: .invalidArgument, message: "A Capture id is required.")
        }
    }

    /// Explicitly shows the device in the platform's simulator application. Trail never does
    /// this implicitly.
    public func presentDevice(deviceID: String) async throws -> DevicePresentationResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).presentDevice(deviceID: deviceID)
        }
    }

    public func toolCapabilities(deviceID: String) async throws -> ToolCapabilityReport {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.toolCapabilities(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func listApplications(deviceID: String) async throws -> ApplicationList {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.listApplications(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func selectApplication(
        deviceID: String,
        applicationID: String,
    ) async throws -> ApplicationOperationReceipt {
        try await performApplicationOperation(
            deviceID: deviceID,
            operation: .select(applicationID),
        )
    }

    public func installApplication(
        deviceID: String,
        bundleURL: URL,
    ) async throws -> ApplicationOperationReceipt {
        guard bundleURL.isFileURL else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Application installation requires a local application artifact.",
                details: [.init(key: "field", value: "bundlePath")],
            )
        }
        return try await TrailProgress.stage("Installing the app") {
            try await performApplicationOperation(
                deviceID: deviceID,
                operation: .install(bundleURL.standardizedFileURL.path),
            )
        }
    }

    public func uninstallApplication(
        deviceID: String,
        applicationID: String,
    ) async throws -> ApplicationOperationReceipt {
        try await performApplicationOperation(
            deviceID: deviceID,
            operation: .uninstall(applicationID),
        )
    }

    public func launchApplication(
        deviceID: String,
        applicationID: String? = nil,
        options: ApplicationLaunchOptions = .init(),
    ) async throws -> ApplicationOperationReceipt {
        try await performApplicationOperation(
            deviceID: deviceID,
            operation: .launch(applicationID, options),
        )
    }

    public func activateApplication(
        deviceID: String,
        applicationID: String? = nil,
    ) async throws -> ApplicationOperationReceipt {
        try await performApplicationOperation(
            deviceID: deviceID,
            operation: .activate(applicationID),
        )
    }

    public func terminateApplication(
        deviceID: String,
        applicationID: String? = nil,
    ) async throws -> ApplicationOperationReceipt {
        try await performApplicationOperation(
            deviceID: deviceID,
            operation: .terminate(applicationID),
        )
    }

    public func resetApplication(
        deviceID: String,
        applicationID: String? = nil,
    ) async throws -> ApplicationOperationReceipt {
        try await performApplicationOperation(
            deviceID: deviceID,
            operation: .reset(applicationID),
        )
    }

    /// Quits the app and erases its data; it stays installed and closed.
    public func clearApplicationData(
        deviceID: String,
        applicationID: String? = nil,
    ) async throws -> ApplicationOperationReceipt {
        try await performApplicationOperation(
            deviceID: deviceID,
            operation: .clearData(applicationID),
        )
    }

    /// One app's details; the data size only when asked for, since it walks the data.
    public func applicationDetails(
        deviceID: String,
        applicationID: String? = nil,
        includeDataSize: Bool = false,
    ) async throws -> ApplicationDetails {
        try validateOperationIdentity(deviceID: deviceID)
        if let applicationID { try validateApplicationIdentity(applicationID) }
        return try await withEnsuredHostWire { wire in
            try await wire.applicationDetails(
                deviceID: deviceID,
                applicationID: applicationID,
                includeDataSize: includeDataSize,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Copies the installed app into `destination`, a folder on this Mac.
    public func exportApplication(
        deviceID: String,
        applicationID: String? = nil,
        destination: URL,
    ) async throws -> ApplicationExport {
        try validateOperationIdentity(deviceID: deviceID)
        if let applicationID { try validateApplicationIdentity(applicationID) }
        let path = destination.standardizedFileURL.path
        return try await withEnsuredHostWire { wire in
            try await wire.exportApplication(
                deviceID: deviceID,
                applicationID: applicationID,
                destination: path,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func openURL(
        deviceID: String,
        url: URL,
    ) async throws -> ApplicationOperationReceipt {
        guard !url.absoluteString.isEmpty, url.scheme?.isEmpty == false else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Application URL must be absolute and include a scheme.",
                details: [.init(key: "field", value: "url")],
            )
        }
        return try await performApplicationOperation(
            deviceID: deviceID,
            operation: .openURL(url),
        )
    }

    private func performApplicationOperation(
        deviceID: String,
        operation: ClientApplicationOperation,
    ) async throws -> ApplicationOperationReceipt {
        try validateOperationIdentity(deviceID: deviceID)
        switch operation {
        case let .select(applicationID),
             let .uninstall(applicationID):
            try validateApplicationIdentity(applicationID)
        case let .launch(applicationID, _),
             let .activate(applicationID),
             let .terminate(applicationID),
             let .reset(applicationID),
             let .clearData(applicationID):
            if let applicationID { try validateApplicationIdentity(applicationID) }
        case .install, .openURL:
            break
        }
        return try await withEnsuredHostWire { wire in
            try await wire.performApplicationOperation(
                deviceID: deviceID,
                operation: operation,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Sends a complete APNs or Firebase JSON object to the specified app.
    public func sendPush(
        deviceID: String,
        applicationID: String,
        payload: Data
    ) async throws -> SimulatedPushReceipt {
        try validateOperationIdentity(deviceID: deviceID)
        try validateApplicationIdentity(applicationID)
        return try await withEnsuredHostWire { wire in
            try await wire.sendPush(
                deviceID: deviceID,
                applicationID: applicationID,
                payload: payload,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    public func readLogBackfill(
        deviceID: String,
        scope: LogBackfillScope,
        applicationID: String? = nil,
        limit: Int = 200,
        lookbackSeconds: Int = 30,
        source: LogSource? = nil,
    ) async throws -> LogBackfillResult {
        try validateOperationIdentity(deviceID: deviceID)
        try LogBackfillContract.validateRequest(
            scope: scope,
            applicationID: applicationID,
            limit: limit,
            lookbackSeconds: lookbackSeconds,
        )
        return try await withEnsuredHostWire { wire in
            try await wire.readLogBackfill(
                deviceID: deviceID,
                scope: scope,
                applicationID: applicationID,
                limit: limit,
                lookbackSeconds: lookbackSeconds,
                source: source,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Writes the device's own log archive (`.logarchive`) into `destinationDirectory` (physical iPhone only; every
    /// other device answers `physical_unsupported`). It takes tens of seconds and produces hundreds of MB: it is the
    /// explicit companion of the backfill, which only reports what Trail has already seen.
    public func exportLogArchive(
        deviceID: String,
        lookbackSeconds: Int? = nil,
        destinationDirectory: String,
    ) async throws -> LogArchiveExport {
        try validateOperationIdentity(deviceID: deviceID)
        if let lookbackSeconds, lookbackSeconds < 1 {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The log archive lookback must be at least one second.",
                details: [.init(key: "field", value: "lookbackSeconds")],
            )
        }
        guard destinationDirectory.hasPrefix("/") else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The log archive destination must be an absolute directory path.",
                details: [.init(key: "field", value: "destinationDirectory")],
            )
        }
        return try await withEnsuredHostWire { wire in
            try await wire.exportLogArchive(
                deviceID: deviceID,
                lookbackSeconds: lookbackSeconds,
                destinationDirectory: destinationDirectory,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func samplePerformance(
        deviceID: String,
        applicationID: String? = nil,
        processID: Int? = nil,
    ) async throws -> PerformanceSample {
        try validateOperationIdentity(deviceID: deviceID)
        if let applicationID {
            try LogBackfillContract.validateRequest(
                scope: .application,
                applicationID: applicationID,
                limit: 1,
                lookbackSeconds: 1,
            )
        }
        guard processID.map({ $0 > 0 }) ?? true else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A performance process ID must be positive.",
                details: [.init(key: "field", value: "processId")],
            )
        }
        return try await withEnsuredHostWire { wire in
            try await wire.samplePerformance(
                deviceID: deviceID,
                applicationID: applicationID,
                processID: processID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func configureNetworkProxy(
        deviceID: String,
        configuration: NetworkProxyConfiguration,
    ) async throws -> NetworkProxyConfigurationResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.configureNetworkProxy(
                deviceID: deviceID,
                configuration: configuration,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func listAppDataSources(
        deviceID: String,
        applicationID: String,
    ) async throws -> AppDataSourceList {
        try validateOperationIdentity(deviceID: deviceID)
        try AppDataClientContract.validateApplicationID(applicationID)
        return try await withEnsuredHostWire { wire in
            try await wire.listAppDataSources(
                deviceID: deviceID,
                applicationID: applicationID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func clearNetworkProxy(deviceID: String) async throws -> NetworkProxyClearResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.clearNetworkProxy(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func probeNetworkProxy(
        deviceID: String,
        trafficID: String,
        applicationID: String,
    ) async throws -> NetworkProxyProbeResult {
        try validateOperationIdentity(deviceID: deviceID)
        _ = try NetworkProxyConfiguration(
            port: 1,
            trafficID: trafficID,
            applicationID: applicationID,
        )
        return try await withEnsuredHostWire { wire in
            try await wire.probeNetworkProxy(
                deviceID: deviceID,
                trafficID: trafficID,
                applicationID: applicationID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Teleports the device to a point; ends a running trip. With `place` the applied location
    /// is titled with it, and the place is remembered in the recents.
    public func setLocation(
        deviceID: String,
        latitude: Double,
        longitude: Double,
        place: LocationPlace? = nil,
    ) async throws -> LocationMutationResult {
        try validateOperationIdentity(deviceID: deviceID)
        try LocationContract.validate(latitude: latitude, longitude: longitude)
        return try await withEnsuredHostWire { wire in
            try await wire.setLocation(
                deviceID: deviceID,
                latitude: latitude,
                longitude: longitude,
                place: place,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func readAppDataContent(
        deviceID: String,
        applicationID: String,
        sourceID: String,
    ) async throws -> AppDataContentResult {
        try validateOperationIdentity(deviceID: deviceID)
        try AppDataClientContract.validateApplicationID(applicationID)
        try AppDataClientContract.validateSourceID(sourceID)
        return try await withEnsuredHostWire { wire in
            try await wire.readAppDataContent(
                deviceID: deviceID,
                applicationID: applicationID,
                sourceID: sourceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func startNetworkTraffic(
        deviceID: String,
        applicationID: String,
        trafficID: String? = nil,
        javascriptOnly: Bool = false,
    ) async throws -> NetworkTrafficState {
        try validateOperationIdentity(deviceID: deviceID)
        try validateApplicationIdentity(applicationID)
        if let trafficID { try validateNetworkTrafficIdentity(trafficID) }
        return try await withEnsuredHostWire { wire in
            try await wire.startNetworkTraffic(
                deviceID: deviceID,
                applicationID: applicationID,
                trafficID: trafficID,
                javascriptOnly: javascriptOnly,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func readAppDataTable(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        table: String,
        offset: Int = 0,
        limit: Int = AppDataClientLimits.defaultPageLimit,
        includeInternal: Bool = false,
    ) async throws -> AppDataTableResult {
        try validateOperationIdentity(deviceID: deviceID)
        try AppDataClientContract.validateApplicationID(applicationID)
        try AppDataClientContract.validateSourceID(sourceID)
        try AppDataClientContract.validateTable(table, offset: offset, limit: limit)
        return try await withEnsuredHostWire { wire in
            try await wire.readAppDataTable(
                deviceID: deviceID,
                applicationID: applicationID,
                sourceID: sourceID,
                table: table,
                offset: offset,
                limit: limit,
                includeInternal: includeInternal,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Teleports the device to `place` (its coordinates), titled with it.
    public func setLocation(
        deviceID: String,
        place: LocationPlace
    ) async throws -> LocationMutationResult {
        try await setLocation(
            deviceID: deviceID,
            latitude: place.coordinates.latitude,
            longitude: place.coordinates.longitude,
            place: place
        )
    }

    public func clearLocation(deviceID: String) async throws -> LocationMutationResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.clearLocation(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Whether the app is a React Native app in Debug whose JavaScript Trail can read through a
    /// reachable Metro, and why not when it cannot. Never opens a debugger session.
    public func reactNativeStatus(deviceID: String, applicationID: String) async throws -> ReactNativeStatus {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.reactNativeStatus(
                deviceID: deviceID,
                applicationID: applicationID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Lets Trail read the app's JavaScript again after another debugger took it (`displaced`).
    /// The next read opens the session; a React Native that allows one debugger then drops the
    /// other one.
    public func reconnectReactNative(deviceID: String, applicationID: String) async throws -> ReactNativeStatus {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.reconnectReactNative(
                deviceID: deviceID,
                applicationID: applicationID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func networkTrafficState(deviceID: String) async throws -> NetworkTrafficState {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.networkTrafficState(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// `deviceID` is optional: a traffic id identifies its device, so the daemon resolves it.
    /// `filter` narrows `list` before `limit` keeps the newest matches.
    public func queryNetworkFlows(
        deviceID: String? = nil,
        trafficID: String,
        operation: NetworkFlowQueryOperation,
        flowID: String? = nil,
        limit: Int = 20,
        filter: NetworkFlowQueryFilter = .none
    ) async throws -> NetworkFlowQueryResult {
        if let deviceID { try validateOperationIdentity(deviceID: deviceID) }
        try validateNetworkTrafficIdentity(trafficID)
        try filter.validate()
        guard (1 ... 100).contains(limit), (operation == .list) == (flowID == nil),
              operation == .list || filter.isEmpty
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Network flow query arguments do not match the selected operation."
            )
        }
        if let flowID { try validateNetworkTrafficIdentity(flowID) }
        return try await withEnsuredHostWire { wire in
            try await wire.queryNetworkFlows(
                deviceID: deviceID,
                trafficID: trafficID,
                operation: operation,
                flowID: flowID,
                limit: limit,
                filter: filter,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    public func listAppPermissions(
        deviceID: String,
        bundleID: String,
    ) async throws -> AppPermissionsResult {
        try validateOperationIdentity(deviceID: deviceID)
        try PermissionContract.validate(bundleID: bundleID)
        return try await withEnsuredHostWire { wire in
            try await wire.listAppPermissions(
                deviceID: deviceID,
                bundleID: bundleID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func setAppPermission(
        deviceID: String,
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus,
    ) async throws -> AppPermissionsResult {
        try validateOperationIdentity(deviceID: deviceID)
        try PermissionContract.validate(bundleID: bundleID)
        return try await withEnsuredHostWire { wire in
            try await wire.setAppPermission(
                deviceID: deviceID,
                bundleID: bundleID,
                kind: kind,
                status: status,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func resetAppPermissions(
        deviceID: String,
        bundleID: String,
    ) async throws -> AppPermissionsResult {
        try validateOperationIdentity(deviceID: deviceID)
        try PermissionContract.validate(bundleID: bundleID)
        return try await withEnsuredHostWire { wire in
            try await wire.resetAppPermissions(
                deviceID: deviceID,
                bundleID: bundleID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func detectBiometricPrompt(deviceID: String) async throws -> BiometricPromptResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.detectBiometricPrompt(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func stopNetworkTraffic(deviceID: String) async throws -> NetworkTrafficState {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.stopNetworkTraffic(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func biometricEnrollment(deviceID: String) async throws -> BiometricEnrollmentResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.biometricEnrollment(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func setBiometricEnrollment(
        deviceID: String,
        enrolled: Bool,
    ) async throws -> BiometricEnrollmentResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.setBiometricEnrollment(
                deviceID: deviceID,
                enrolled: enrolled,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func respondToBiometricPrompt(
        deviceID: String,
        outcome: BiometricMatchOutcome,
    ) async throws -> BiometricMatchResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.respondToBiometricPrompt(
                deviceID: deviceID,
                outcome: outcome,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func readClipboard(deviceID: String) async throws -> ClipboardReadResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.readClipboard(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func writeClipboard(
        deviceID: String,
        text: String,
    ) async throws -> ClipboardWriteResult {
        try validateOperationIdentity(deviceID: deviceID)
        try ClipboardContract.validate(text: text)
        return try await withEnsuredHostWire { wire in
            try await wire.writeClipboard(
                deviceID: deviceID,
                text: text,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Why the device has, or lacks, its physical shell. Read-only; works while it is stopped.
    public func diagnoseDeviceFrame(deviceID: String) async throws -> DeviceShellFrameDiagnosisReport {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.diagnoseDeviceFrame(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// Rewrites the device's host configuration so it has its shell (Android: the AVD's `skin.*`
    /// lines, after a backup beside `config.ini`). Only `confirm: true` writes; otherwise the
    /// report carries the plan. Call it only when the person asked for the repair.
    public func repairDeviceFrame(
        deviceID: String,
        confirm: Bool
    ) async throws -> DeviceShellFrameRepairReport {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.repairDeviceFrame(
                deviceID: deviceID,
                confirm: confirm,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// The screen as it is now, to look at; nothing is saved (a Capture keeps an image).
    public func captureScreenImage(deviceID: String) async throws -> ScreenCapture {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).captureScreenImage(
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    public func capturePerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
    ) async throws -> PerceptionSnapshot {
        try validateOperationIdentity(deviceID: deviceID)
        if let applicationID { try validateApplicationIdentity(applicationID) }
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).capturePerceptionSnapshot(
                deviceID: deviceID,
                applicationID: applicationID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Captures the Runtime-owned, bounded projection intended for agent protocol surfaces.
    public func captureAgentPerceptionSnapshot(
        deviceID: String,
        applicationID: String?
    ) async throws -> PerceptionSnapshot {
        try await captureAgentPerceptionSnapshot(deviceID: deviceID, applicationID: applicationID, include: [])
    }

    /// The agent projection with the layers its lean default leaves out: the
    /// keyboard's keys, and off-screen elements as elements that say their side.
    public func captureAgentPerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
        include: Set<PerceptionLayer>
    ) async throws -> PerceptionSnapshot {
        try validateOperationIdentity(deviceID: deviceID)
        if let applicationID { try validateApplicationIdentity(applicationID) }
        if !include.isEmpty {
            return try await withEnsuredHostWire { wire in
                try await wire.captureAgentPerceptionSnapshot(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    include: include,
                    clientKind: clientKind,
                    clientInstanceID: clientInstanceID
                )
            }
        }
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.wireFactory.makeClient(for: endpoint).captureAgentPerceptionSnapshot(
                deviceID: deviceID,
                applicationID: applicationID,
                include: include,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID
            )
        }
    }

    /// `scroll` (J3): scrolls until `request.until` qualifies, or one page without
    /// it. One algorithm in the daemon for CLI, MCP and Desktop. Failures carry `swipes` and
    /// `direction` in the error details.
    public func scroll(
        deviceID: String,
        request: ScrollRequest
    ) async throws -> ScrollResult {
        try await scroll(deviceID: deviceID, request: request, agentEvidence: false)
    }

    /// `scroll` with the agent's compact snapshot projection (MCP).
    public func scrollAgent(
        deviceID: String,
        request: ScrollRequest
    ) async throws -> ScrollResult {
        try await scroll(deviceID: deviceID, request: request, agentEvidence: true)
    }

    private func scroll(
        deviceID: String,
        request: ScrollRequest,
        agentEvidence: Bool
    ) async throws -> ScrollResult {
        try validateOperationIdentity(deviceID: deviceID)
        if let applicationID = request.applicationID { try validateApplicationIdentity(applicationID) }
        return try await TrailProgress.stage(
            "Scrolling",
            totalSeconds: Double(request.timeoutMilliseconds) / 1_000
        ) {
            try await withEnsuredHostEndpoint { host, endpoint in
                try await host.wireFactory.makeClient(for: endpoint).scroll(
                    deviceID: deviceID,
                    request: request,
                    clientKind: clientKind,
                    clientInstanceID: clientInstanceID,
                    agentEvidence: agentEvidence
                )
            }
        }
    }

    public func waitForSynchronization(
        deviceID: String,
        applicationID: String? = nil,
        policy: InputCompletionPolicy,
        baseline: ObservationReference? = nil,
        visualBaseline: VisualObservationReference? = nil,
    ) async throws -> SynchronizationWaitResult {
        try await waitForSynchronization(
            deviceID: deviceID,
            applicationID: applicationID,
            policy: policy,
            baseline: baseline,
            visualBaseline: visualBaseline,
            agentEvidence: false
        )
    }

    public func waitForAgentSynchronization(
        deviceID: String,
        applicationID: String? = nil,
        policy: InputCompletionPolicy,
        baseline: ObservationReference? = nil,
        visualBaseline: VisualObservationReference? = nil
    ) async throws -> SynchronizationWaitResult {
        try await waitForSynchronization(
            deviceID: deviceID,
            applicationID: applicationID,
            policy: policy,
            baseline: baseline,
            visualBaseline: visualBaseline,
            agentEvidence: true
        )
    }

    /// Waits for one element condition (D7): the element is read where the tap
    /// resolves it, with the same query and the tolerant fallback (D8).
    /// `timedOut`/`failed` carry the last state seen in `synchronization.element`.
    public func waitForElement(
        deviceID: String,
        applicationID: String?,
        condition: ElementWaitCondition,
        timeoutMilliseconds: UInt64 = SynchronizationLimits.defaultTimeoutMilliseconds,
        pollIntervalMilliseconds: UInt64 = SynchronizationLimits.defaultPollIntervalMilliseconds,
    ) async throws -> SynchronizationWaitResult {
        try await waitForElement(
            deviceID: deviceID,
            applicationID: applicationID,
            condition: condition,
            timeoutMilliseconds: timeoutMilliseconds,
            pollIntervalMilliseconds: pollIntervalMilliseconds,
            agentEvidence: false
        )
    }

    /// `waitForElement` with the agent's compact snapshot projection (MCP).
    public func waitForAgentElement(
        deviceID: String,
        applicationID: String?,
        condition: ElementWaitCondition,
        timeoutMilliseconds: UInt64 = SynchronizationLimits.defaultTimeoutMilliseconds,
        pollIntervalMilliseconds: UInt64 = SynchronizationLimits.defaultPollIntervalMilliseconds,
    ) async throws -> SynchronizationWaitResult {
        try await waitForElement(
            deviceID: deviceID,
            applicationID: applicationID,
            condition: condition,
            timeoutMilliseconds: timeoutMilliseconds,
            pollIntervalMilliseconds: pollIntervalMilliseconds,
            agentEvidence: true
        )
    }

    private func waitForElement(
        deviceID: String,
        applicationID: String?,
        condition: ElementWaitCondition,
        timeoutMilliseconds: UInt64,
        pollIntervalMilliseconds: UInt64,
        agentEvidence: Bool
    ) async throws -> SynchronizationWaitResult {
        try validateOperationIdentity(deviceID: deviceID)
        if let applicationID { try validateApplicationIdentity(applicationID) }
        let policy = try InputCompletionPolicy(
            mode: .element,
            applicationID: applicationID,
            timeoutMilliseconds: timeoutMilliseconds,
            pollIntervalMilliseconds: pollIntervalMilliseconds,
            quietWindowMilliseconds: min(
                SynchronizationLimits.defaultQuietWindowMilliseconds,
                timeoutMilliseconds
            )
        )
        return try await TrailProgress.stage(
            "Waiting for the element (\(condition.until.rawValue))",
            totalSeconds: Double(timeoutMilliseconds) / 1_000
        ) {
            try await withEnsuredHostEndpoint { host, endpoint in
                try await host.wireFactory.makeClient(for: endpoint).waitForElement(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    clientKind: clientKind,
                    clientInstanceID: clientInstanceID,
                    policy: policy,
                    condition: condition,
                    agentEvidence: agentEvidence
                )
            }
        }
    }

    private func waitForSynchronization(
        deviceID: String,
        applicationID: String?,
        policy: InputCompletionPolicy,
        baseline: ObservationReference?,
        visualBaseline: VisualObservationReference?,
        agentEvidence: Bool
    ) async throws -> SynchronizationWaitResult {
        try validateOperationIdentity(deviceID: deviceID)
        if let applicationID {
            try validateApplicationIdentity(applicationID)
        }
        guard policy.mode != .dispatch, policy.mode != .element else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "An explicit wait requires change or settled mode; element waits use waitForElement.",
            )
        }
        if let policyApplicationID = policy.applicationID,
           policyApplicationID != applicationID
        {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Wait application identifiers must agree.",
            )
        }
        if let baseline, let applicationID {
            guard baseline.applicationID == applicationID
            else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "The wait baseline belongs to a different application.",
                )
            }
        }
        if let baseline, let visualBaseline, baseline.deviceID != visualBaseline.deviceID {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The semantic and visual wait baselines belong to different devices.",
            )
        }
        return try await TrailProgress.stage(
            policy.mode == .settled ? "Waiting for the screen to settle" : "Waiting for the screen to change",
            totalSeconds: Double(policy.timeoutMilliseconds) / 1_000
        ) {
            try await withEnsuredHostEndpoint { host, endpoint in
            let wire = host.wireFactory.makeClient(for: endpoint)
            return if agentEvidence {
                try await wire.waitForAgentSynchronization(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    clientKind: clientKind,
                    clientInstanceID: clientInstanceID,
                    policy: policy,
                    baseline: baseline,
                    visualBaseline: visualBaseline
                )
            } else {
                try await wire.waitForSynchronization(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    clientKind: clientKind,
                    clientInstanceID: clientInstanceID,
                    policy: policy,
                    baseline: baseline,
                    visualBaseline: visualBaseline
                )
            }
            }
        }
    }

    /// Opens one forward-only native log producer and keeps its Runtime Session leased until close.
    public func followLogs(
        deviceID: String,
        scope: LogBackfillScope,
        applicationID: String? = nil,
        source: LogSource? = nil,
    ) async throws -> LogFollow {
        try validateOperationIdentity(deviceID: deviceID)
        try LogBackfillContract.validateRequest(
            scope: scope,
            applicationID: applicationID,
            limit: 1,
            lookbackSeconds: 1,
        )
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.logFollowOpener.open(
                endpoint: endpoint,
                deviceID: deviceID,
                scope: scope,
                applicationID: applicationID,
                source: source,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    /// Opens bounded live Network events for one configured capture.
    public func openNetworkEvents(
        deviceID: String,
        trafficID: String,
    ) async throws -> NetworkEventStream {
        try validateOperationIdentity(deviceID: deviceID)
        guard !trafficID.isEmpty,
              trafficID.utf8.count <= 255,
              trafficID == trafficID.trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The Network capture ID is invalid.",
                details: [.init(key: "field", value: "trafficId")],
            )
        }
        return try await withEnsuredHostEndpoint { host, endpoint in
            try await host.networkEventStreamOpener.open(
                endpoint: endpoint,
                deviceID: deviceID,
                trafficID: trafficID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
            )
        }
    }

    func validateApplicationIdentity(_ applicationID: String) throws {
        let normalized = applicationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized == applicationID,
              !normalized.isEmpty,
              normalized.lengthOfBytes(using: .utf8) <= 255,
              normalized.unicodeScalars.allSatisfy({ scalar in
                  !CharacterSet.whitespacesAndNewlines.contains(scalar)
                      && !CharacterSet.controlCharacters.contains(scalar)
              })
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The application ID is invalid.",
                details: [.init(key: "field", value: "applicationId")],
            )
        }
    }

    private func validateNetworkTrafficIdentity(_ trafficID: String) throws {
        guard !trafficID.isEmpty,
              trafficID.utf8.count <= 255,
              trafficID == trafficID.trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The Network capture ID is invalid.",
                details: [.init(key: "field", value: "trafficId")],
            )
        }
    }
}

/// The names of the devices shutting down at this moment, reported on every change.
private actor DeviceShutdownProgress {
    private var names: [String]
    private let report: (@Sendable ([String]) -> Void)?

    init(names: [String], report: (@Sendable ([String]) -> Void)?) {
        self.names = names
        self.report = report
    }

    func began(_ name: String) {
        names.append(name)
        report?(names)
    }

    func finished(_ name: String) {
        if let index = names.firstIndex(of: name) { names.remove(at: index) }
        report?(names)
    }
}
