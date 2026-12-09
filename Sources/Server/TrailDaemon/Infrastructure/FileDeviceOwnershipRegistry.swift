import Foundation
import Synchronization
import TrailInstallation
import TrailRuntime

/// Device ownership among the Trails on this Mac, kept in one shared folder.
///
/// Per device, three files:
/// - `<device>.lock`: held with `flock` by the owning daemon for as long as it owns the device. The
///   kernel drops the lock when that process dies, so a crashed daemon never keeps a device.
/// - `<device>.holder.json`: who holds the lock, for the message the user sees.
/// - `<device>.release.json`: another Trail asking for the device. The holder lets go, and until the
///   asking Trail takes it (or the request expires) nobody else may: the holder's own clients,
///   reconnecting, are told the device is in use instead of taking it back.
/// - `<device>.release-ack.json`: the holder's answer to that request and where it is in letting go,
///   so the asking Trail tells a holder that never answered from one still ending its Session.
final class FileDeviceOwnershipRegistry: DeviceOwnershipRegistry, @unchecked Sendable {
    /// A release request outlives its Trail's wait so that Trail can open its Session, but not
    /// forever: one never acted on stops reserving the device.
    static let requestLifetimeMilliseconds: Int64 = 120_000
    /// The shared folder is watched with a file-system source, so a request, an answer or a holder
    /// change wakes the readers at once. These intervals are only what no file event covers.
    ///
    /// Safety net while nothing stands: a holder that died leaves its stale files and no event
    /// (the kernel drops its lock silently), and a source on a folder that was moved is reinstalled.
    static let safetyIntervalNanoseconds: UInt64 = 30_000_000_000
    /// While a request stands against a device this daemon owns, it is handed to `release` again at
    /// this pace until the device is let go (a retry, not a poll: the holder's own work gates it).
    static let retryIntervalNanoseconds: UInt64 = 1_000_000_000
    /// While this daemon waits for a holder to let go, the lock (kernel state, no file event) is
    /// probed at most this far apart; file events wake the wait sooner.
    static let requestProbeIntervalNanoseconds: UInt64 = 1_000_000_000
    /// After a file event, the wait lets the holder's unlock land: it follows its file removals by
    /// microseconds, and the event is delivered before the lock is free.
    static let settleNanoseconds: UInt64 = 20_000_000
    /// How long a holder has to answer a request before the asking Trail says it did not.
    static let defaultAcknowledgementTimeoutNanoseconds: UInt64 = 5_000_000_000

    private struct ReleaseRequest: Codable {
        let requester: DeviceHolder
        let requestedAtMilliseconds: Int64
    }

    private struct ReleaseAcknowledgement: Codable {
        let requestedAtMilliseconds: Int64
        let holder: DeviceHolder
        let phase: DeviceReleasePhase
        let updatedAtMilliseconds: Int64
    }

    private struct State {
        var owned: Set<DeviceID> = []
        /// Devices whose exclusive Wi-Fi heartbeat this daemon holds (not Session ownership, so
        /// never published in `ownedDevices()`, but coordinated across Trails on this Mac).
        var heartbeats: Set<DeviceID> = []
        /// The request each owned or heartbeat-held device is answering, by its time.
        var answering: [DeviceID: Int64] = [:]
        var sessionRelease: (@Sendable (DeviceID, DeviceHolder) async -> Void)?
        var heartbeatRelease: (@Sendable (DeviceID) async -> Void)?
        var watch: Task<Void, Never>?
        /// The file-system source on the shared folder, installed lazily and again after a reset.
        var directoryWatch: (any DispatchSourceFileSystemObject)?
        /// Tells an installation from the next: a stale source's reset never drops its successor.
        var directoryWatchToken: UUID?
        /// A caller is between reserving the slot and installing its source (only one installs).
        var directoryWatchReserved = false
    }

    private let directory: URL
    private let me: @Sendable () -> DeviceHolder
    private let processIsAlive: @Sendable (Int32) -> Bool
    private let now: @Sendable () -> Int64
    private let acknowledgementTimeoutNanoseconds: UInt64
    private let state = Mutex(State())
    private let published = OwnedDeviceSet()
    private let changes = DirectoryChangeSignal()
    private let watchQueue = DispatchQueue(label: "app.vivaz.trail.daemon.device-ownership.watch", qos: .utility)
    private let logger = TrailLogger(.daemon, "device-ownership")

    init(
        directory: URL,
        dataHome: URL,
        executable: URL? = Bundle.main.executableURL,
        buildIdentity: String? = TrailBuildIdentity.current,
        processID: Int32 = getpid(),
        processIsAlive: @escaping @Sendable (Int32) -> Bool = FileDeviceOwnershipRegistry.isAlive,
        now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        acknowledgementTimeoutNanoseconds: UInt64 = FileDeviceOwnershipRegistry.defaultAcknowledgementTimeoutNanoseconds
    ) {
        self.directory = directory
        self.acknowledgementTimeoutNanoseconds = acknowledgementTimeoutNanoseconds
        self.processIsAlive = processIsAlive
        self.now = now
        let dataHomePath = dataHome.standardizedFileURL.path
        let executablePath = executable?.path
        self.me = {
            DeviceHolder(
                processID: processID,
                dataHome: dataHomePath,
                executable: executablePath,
                buildIdentity: buildIdentity,
                sinceMilliseconds: now()
            )
        }
    }

    deinit {
        state.withLock { state in
            if let watch = state.directoryWatch { watch.cancel() }
        }
    }

    static func isAlive(_ processID: Int32) -> Bool {
        guard processID > 0 else { return false }
        return kill(processID, 0) == 0 || errno == EPERM
    }

    // MARK: - DeviceOwnershipRegistry

    func acquire(_ deviceID: DeviceID) throws -> any DeviceOwnership {
        let me = me()
        if let request = pendingRequest(for: deviceID), request.requester.processID != me.processID {
            throw request.requester.inUseError(
                deviceID: deviceID,
                message: "Another Trail on this Mac is taking this device over."
            )
        }
        if let holder = foreignHeartbeatHolder(of: deviceID, me: me.processID) {
            throw holder.inUseError(deviceID: deviceID)
        }
        try ensureDirectory()
        startWatchingDirectory()
        let lockPath = path(deviceID, "lock")
        let descriptor = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            let code = errno
            logger.debug("Could not open the ownership lock", ["device": .public(deviceID), "errno": .public(code)])
            throw TrailError(
                code: .internal,
                message: "Could not open the device's ownership lock.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "errno", value: String(code)),
                ]
            )
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            logger.debug("Device is held by another Trail", ["device": .public(deviceID)])
            throw (readHolder(deviceID) ?? DeviceHolder(
                processID: 0, dataHome: "", executable: nil, buildIdentity: nil, sinceMilliseconds: 0
            )).inUseError(deviceID: deviceID)
        }
        write(me, to: path(deviceID, "holder.json"))
        // The device this Trail asked for is now its own: the reservation is spent.
        if pendingRequest(for: deviceID)?.requester.processID == me.processID {
            remove(path(deviceID, "release.json"))
        }
        state.withLock { _ = $0.owned.insert(deviceID) }
        published.insert(deviceID)
        logger.debug("Owns device", ["device": .public(deviceID)])
        return FileDeviceOwnership(descriptor: descriptor) { [weak self] in
            guard let self else { return }
            let clearAnswer = self.state.withLock { state -> Bool in
                state.owned.remove(deviceID)
                guard !state.heartbeats.contains(deviceID) else { return false }
                return state.answering.removeValue(forKey: deviceID) != nil
            }
            if self.readHolder(deviceID)?.processID == me.processID {
                self.remove(self.path(deviceID, "holder.json"))
            }
            if clearAnswer { self.remove(self.path(deviceID, "release-ack.json")) }
            self.published.remove(deviceID)
            self.logger.debug("Released device", ["device": .public(deviceID)])
        }
    }

    /// Acquires the exclusive Wi-Fi heartbeat lease for `deviceID`, returning `nil` when another
    /// Trail holds the device (Session or heartbeat) or has a standing release request for it.
    /// Does not enter `ownedDevices()` — holding a heartbeat alone never starts crash watching.
    func acquireHeartbeat(_ deviceID: DeviceID) -> (any DeviceOwnership)? {
        let me = me()
        if let request = pendingRequest(for: deviceID), request.requester.processID != me.processID {
            return nil
        }
        if foreignSessionHolder(of: deviceID, me: me.processID) != nil {
            return nil
        }
        do {
            try ensureDirectory()
        } catch {
            return nil
        }
        startWatchingDirectory()
        let lockPath = path(deviceID, "heartbeat.lock")
        let descriptor = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            logger.debug("Could not open the heartbeat lock", ["device": .public(deviceID), "errno": .public(errno)])
            return nil
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            logger.debug("Heartbeat is held by another Trail", ["device": .public(deviceID)])
            return nil
        }
        write(me, to: path(deviceID, "heartbeat.holder.json"))
        if pendingRequest(for: deviceID)?.requester.processID == me.processID {
            remove(path(deviceID, "release.json"))
        }
        state.withLock { _ = $0.heartbeats.insert(deviceID) }
        logger.debug("Acquired Wi-Fi heartbeat lease", ["device": .public(deviceID)])
        return FileDeviceOwnership(descriptor: descriptor) { [weak self] in
            guard let self else { return }
            let clearAnswer = self.state.withLock { state -> Bool in
                state.heartbeats.remove(deviceID)
                guard !state.owned.contains(deviceID) else { return false }
                return state.answering.removeValue(forKey: deviceID) != nil
            }
            if self.readHeartbeatHolder(deviceID)?.processID == me.processID {
                self.remove(self.path(deviceID, "heartbeat.holder.json"))
            }
            if clearAnswer { self.remove(self.path(deviceID, "release-ack.json")) }
            self.logger.debug("Released Wi-Fi heartbeat lease", ["device": .public(deviceID)])
        }
    }

    func ownedDevices() -> AsyncStream<Set<DeviceID>> {
        published.observe()
    }

    func holderChanges() -> AsyncStream<Void> {
        startWatchingDirectory()
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let signal = changes
        let task = Task { [weak self] in
            var seen = signal.generation()
            continuation.yield()
            while !Task.isCancelled {
                // A file event, or the safety net: a holder that died changes no file.
                guard let woken = await signal.wait(after: seen, timeoutNanoseconds: Self.safetyIntervalNanoseconds) else {
                    return
                }
                seen = woken
                self?.startWatchingDirectory()
                continuation.yield()
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    func foreignHolder(of deviceID: DeviceID) -> DeviceHolder? {
        let me = me()
        if let request = pendingRequest(for: deviceID), request.requester.processID != me.processID {
            return request.requester
        }
        if let session = foreignSessionHolder(of: deviceID, me: me.processID) {
            return session
        }
        return foreignHeartbeatHolder(of: deviceID, me: me.processID)
    }

    private func foreignSessionHolder(of deviceID: DeviceID, me myProcessID: Int32) -> DeviceHolder? {
        guard isLocked(deviceID) else { return nil }
        guard let holder = readHolder(deviceID) else {
            return DeviceHolder(processID: 0, dataHome: "", executable: nil, buildIdentity: nil, sinceMilliseconds: 0)
        }
        return holder.processID == myProcessID ? nil : holder
    }

    private func foreignHeartbeatHolder(of deviceID: DeviceID, me myProcessID: Int32) -> DeviceHolder? {
        guard isHeartbeatLocked(deviceID) else { return nil }
        guard let holder = readHeartbeatHolder(deviceID) else {
            return DeviceHolder(processID: 0, dataHome: "", executable: nil, buildIdentity: nil, sinceMilliseconds: 0)
        }
        return holder.processID == myProcessID ? nil : holder
    }

    /// Whether another Trail holds some device of `namespaces` now. The files only carry a
    /// sanitized name, so the namespace is read from its prefix (namespaces never need sanitizing).
    /// Reading only: what lets a daemon leave a shared resource (the adb server) alone while another
    /// Trail drives a device through it.
    func anotherTrailHoldsDevice(in namespaces: Set<DeviceNamespace>) -> Bool {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            logger.debug("device owners folder unreadable; no other holder assumed", ["error": .error(error)])
            return false
        }
        let prefixes = namespaces.map { "\($0.rawValue)_" }
        let myProcessID = me().processID
        for name in names where name.hasSuffix(".lock") && prefixes.contains(where: name.hasPrefix) {
            let stem = String(name.dropLast(".lock".count))
            guard Self.isLocked(atPath: directory.appendingPathComponent(name).path) else { continue }
            let holderPath = directory.appendingPathComponent("\(stem).holder.json").path
            guard let data = FileManager.default.contents(atPath: holderPath) else { return true }
            do {
                if try JSONDecoder().decode(DeviceHolder.self, from: data).processID != myProcessID { return true }
            } catch {
                logger.debug("Unreadable device holder; counted as another Trail", ["error": .error(error)])
                return true
            }
        }
        return false
    }

    func requestRelease(_ deviceID: DeviceID, timeoutNanoseconds: UInt64) async throws -> DeviceHolder? {
        let me = me()
        guard let previous = foreignHolder(of: deviceID) else { return nil }
        try ensureDirectory()
        startWatchingDirectory()
        var seen = changes.generation()
        let request = ReleaseRequest(requester: me, requestedAtMilliseconds: now())
        remove(path(deviceID, "release-ack.json"))
        write(request, to: path(deviceID, "release.json"))
        logger.notice(
            "Asked another Trail to release a device",
            [
                "device": .public(deviceID),
                "holder.pid": .public(previous.processID),
                "holder.home": .private(previous.dataHome),
            ]
        )
        // A holder of another build may predate the answer file and still let go: only a holder of
        // this build is called unresponsive early; any other gets the whole wait.
        let answersRequests = previous.buildIdentity != nil && previous.buildIdentity == me.buildIdentity
        let start = DispatchTime.now().uptimeNanoseconds
        let acknowledgementDeadline = start &+ min(acknowledgementTimeoutNanoseconds, timeoutNanoseconds)
        let deadline = start &+ timeoutNanoseconds
        var phase: DeviceReleasePhase?
        while true {
            if !isLocked(deviceID), !isHeartbeatLocked(deviceID) {
                logger.notice(
                    "Another Trail released a device",
                    [
                        "device": .public(deviceID),
                        "holder.pid": .public(previous.processID),
                        "elapsed.ms": .public((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000),
                    ]
                )
                return previous
            }
            if let answer = readAcknowledgement(deviceID),
               answer.requestedAtMilliseconds == request.requestedAtMilliseconds
            {
                if answer.phase != phase {
                    logger.notice(
                        "Another Trail is releasing a device",
                        ["device": .public(deviceID), "phase": .public(answer.phase)]
                    )
                }
                phase = answer.phase
            }
            let current = DispatchTime.now().uptimeNanoseconds
            if phase == nil, current >= (answersRequests ? acknowledgementDeadline : deadline) {
                throw withdraw(request, deviceID: deviceID, failure: releaseFailure(
                    deviceID: deviceID,
                    holder: previous,
                    reason: "holder_unresponsive",
                    phase: nil,
                    message: "The other Trail did not answer. Quit it or stop its daemon, then try again."
                ))
            }
            if current >= deadline {
                throw withdraw(request, deviceID: deviceID, failure: releaseFailure(
                    deviceID: deviceID,
                    holder: previous,
                    reason: "holder_still_releasing",
                    phase: phase,
                    message: "The other Trail is still letting the device go. Try again in a moment."
                ))
            }
            // Woken by the folder's events (the answer, the holder's files going); the lock itself
            // raises none, so the wait never outlasts the probe interval or the nearest deadline.
            let nearest = phase == nil && answersRequests ? acknowledgementDeadline : deadline
            let untilNearest = nearest > current ? nearest - current : 0
            let timeout = min(Self.requestProbeIntervalNanoseconds, max(untilNearest, 1_000_000))
            guard let woken = await changes.wait(after: seen, timeoutNanoseconds: timeout) else {
                throw CancellationError()
            }
            if woken != seen { try await Task.sleep(nanoseconds: Self.settleNanoseconds) }
            seen = woken
        }
    }

    /// Takes this Trail's request back after it failed, so it stops reserving the device.
    private func withdraw(_ request: ReleaseRequest, deviceID: DeviceID, failure: TrailError) -> TrailError {
        if pendingRequest(for: deviceID)?.requestedAtMilliseconds == request.requestedAtMilliseconds {
            remove(path(deviceID, "release.json"))
        }
        logger.notice(
            "Another Trail did not release a device",
            [
                "device": .public(deviceID),
                "error": .error(failure),
            ]
        )
        return failure
    }

    private func releaseFailure(
        deviceID: DeviceID,
        holder: DeviceHolder,
        reason: String,
        phase: DeviceReleasePhase?,
        message: String
    ) -> TrailError {
        var details = holder.inUseError(deviceID: deviceID).details
        details.append(.init(key: "reason", value: reason))
        if let phase { details.append(.init(key: "holderPhase", value: phase.rawValue)) }
        details.append(.init(key: "remediation", value: Self.remediation(for: holder)))
        return TrailError(code: .timeout, message: message, retryable: true, details: details)
    }

    /// What the user can do when the other Trail does not let go: quit it, or stop its daemon by
    /// its data folder, then take the device over again.
    static func remediation(for holder: DeviceHolder) -> String {
        guard !holder.dataHome.isEmpty else {
            return "Quit the other Trail on this Mac, then take the device over again."
        }
        let folder = "'" + holder.dataHome.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "Quit the other Trail (data folder \(holder.dataHome)) or stop its daemon with "
            + "`\(TrailProduct.homeEnvironmentKey)=\(folder) trail daemon stop`, then take the device over again."
    }

    func watchReleaseRequests(_ release: @escaping @Sendable (DeviceID, DeviceHolder) async -> Void) {
        state.withLock { $0.sessionRelease = release }
        ensureReleaseWatch()
    }

    /// Registers the handler called when another Trail asks this daemon to surrender a device whose
    /// Wi-Fi heartbeat it holds.
    func watchHeartbeatReleaseRequests(_ release: @escaping @Sendable (DeviceID) async -> Void) {
        state.withLock { $0.heartbeatRelease = release }
        ensureReleaseWatch()
    }

    private func ensureReleaseWatch() {
        startWatchingDirectory()
        let alreadyRunning = state.withLock { $0.watch != nil }
        guard !alreadyRunning else { return }
        let signal = changes
        let task = Task { [weak self] in
            var seen = signal.generation()
            var interval = Self.safetyIntervalNanoseconds
            var first = true
            while !Task.isCancelled {
                // The first pass is at once (a request may already stand); then a file event wakes
                // it, or the interval: the retry pace while a request stands, the safety net otherwise.
                if !first {
                    guard let woken = await signal.wait(after: seen, timeoutNanoseconds: interval) else { return }
                    seen = woken
                }
                first = false
                guard let self else { return }
                self.startWatchingDirectory()
                let standing = self.standingRequests()
                interval = standing.isEmpty ? Self.safetyIntervalNanoseconds : Self.retryIntervalNanoseconds
                for (deviceID, requester) in standing {
                    let handlers = self.state.withLock { state in
                        (
                            session: state.owned.contains(deviceID) ? state.sessionRelease : nil,
                            heartbeat: state.heartbeats.contains(deviceID) ? state.heartbeatRelease : nil
                        )
                    }
                    if let heartbeat = handlers.heartbeat {
                        await heartbeat(deviceID)
                    }
                    if let session = handlers.session {
                        await session(deviceID, requester)
                    }
                }
            }
        }
        let installed = state.withLock { state -> Bool in
            guard state.watch == nil else { return false }
            state.watch = task
            return true
        }
        if !installed { task.cancel() }
    }

    func reportReleasePhase(_ deviceID: DeviceID, _ phase: DeviceReleasePhase) {
        guard let requestedAt = state.withLock({ $0.answering[deviceID] }) else { return }
        if readAcknowledgement(deviceID).map({ $0.requestedAtMilliseconds == requestedAt && $0.phase == phase }) == true {
            return
        }
        write(
            ReleaseAcknowledgement(
                requestedAtMilliseconds: requestedAt,
                holder: me(),
                phase: phase,
                updatedAtMilliseconds: now()
            ),
            to: path(deviceID, "release-ack.json")
        )
    }

    func stopWatching() {
        state.withLock { state in
            state.watch?.cancel()
            state.watch = nil
            state.sessionRelease = nil
            state.heartbeatRelease = nil
        }
    }

    // MARK: - Folder watch

    /// Watches the shared folder with a `DispatchSource` (kqueue vnode): every file created, renamed
    /// or removed in it (the files here are written atomically, so each write is a rename) signals
    /// `changes`. Idempotent; installed again once a folder that was moved or removed is back.
    private func startWatchingDirectory() {
        // Reserve the slot before opening anything: only one caller installs, the others return
        // without ever opening a descriptor.
        let reserved = state.withLock { state -> Bool in
            guard state.directoryWatch == nil, !state.directoryWatchReserved else { return false }
            state.directoryWatchReserved = true
            return true
        }
        guard reserved else { return }
        var installed = false
        defer {
            if !installed { state.withLock { $0.directoryWatchReserved = false } }
        }
        do {
            try ensureDirectory()
        } catch {
            logger.debug("Shared device owners folder not watchable; cause=\(error: error)")
            return
        }
        let descriptor = open(directory.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            logger.debug("Shared device owners folder not watchable; errno=\(code, privacy: .public)")
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename],
            queue: watchQueue
        )
        let token = UUID()
        // The handler holds its source until the source is cancelled (which drops the handlers).
        source.setEventHandler { [weak self] in
            guard let self else { return }
            if !source.data.intersection([.delete, .rename]).isEmpty {
                // The folder itself went: this source watches a dead inode. The next reader
                // reinstalls it on the folder that is there now.
                self.resetDirectoryWatch(token, source: source)
            }
            self.changes.signal()
        }
        source.setCancelHandler { close(descriptor) }
        state.withLock { state in
            state.directoryWatch = source
            state.directoryWatchToken = token
            state.directoryWatchReserved = false
        }
        installed = true
        source.resume()
        logger.debug("Watching the shared device owners folder")
    }

    private func resetDirectoryWatch(_ token: UUID, source: any DispatchSourceFileSystemObject) {
        let dropped = state.withLock { state -> Bool in
            guard state.directoryWatchToken == token else { return false }
            state.directoryWatch = nil
            state.directoryWatchToken = nil
            return true
        }
        if dropped {
            source.cancel()
            logger.debug("The shared device owners folder moved or was removed; the watch is reset")
        }
    }

    // MARK: - Files

    /// Requests standing against devices this daemon still owns. A new one is acknowledged at once;
    /// every one is handed back on each tick until the device is let go, so a holder whose first
    /// answer could not let go (a Session starting, ending or in quarantine) tries again.
    private func standingRequests() -> [(DeviceID, DeviceHolder)] {
        let me = me()
        let held = state.withLock { $0.owned.union($0.heartbeats) }
        var result: [(DeviceID, DeviceHolder)] = []
        for deviceID in held {
            guard let request = pendingRequest(for: deviceID),
                  request.requester.processID != me.processID
            else {
                state.withLock { _ = $0.answering.removeValue(forKey: deviceID) }
                continue
            }
            let isNew = state.withLock { state in
                guard state.answering[deviceID] != request.requestedAtMilliseconds else { return false }
                state.answering[deviceID] = request.requestedAtMilliseconds
                return true
            }
            if isNew {
                logger.notice(
                    "Another Trail asked for a device",
                    [
                        "device": .public(deviceID),
                        "requester.pid": .public(request.requester.processID),
                        "requester.home": .private(request.requester.dataHome),
                    ]
                )
                reportReleasePhase(deviceID, .acknowledged)
            }
            result.append((deviceID, request.requester))
        }
        return result
    }

    /// A release request still in force: its Trail alive and the request recent.
    private func pendingRequest(for deviceID: DeviceID) -> ReleaseRequest? {
        let file = path(deviceID, "release.json")
        guard let data = FileManager.default.contents(atPath: file) else { return nil }
        let request: ReleaseRequest
        do {
            request = try JSONDecoder().decode(ReleaseRequest.self, from: data)
        } catch {
            logger.debug("Unreadable release request", ["device": .public(deviceID), "error": .error(error)])
            remove(file)
            return nil
        }
        guard processIsAlive(request.requester.processID),
              now() - request.requestedAtMilliseconds < Self.requestLifetimeMilliseconds
        else {
            remove(file)
            return nil
        }
        return request
    }

    private func readAcknowledgement(_ deviceID: DeviceID) -> ReleaseAcknowledgement? {
        guard let data = FileManager.default.contents(atPath: path(deviceID, "release-ack.json")) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(ReleaseAcknowledgement.self, from: data)
        } catch {
            logger.debug("Unreadable release answer", ["device": .public(deviceID), "error": .error(error)])
            return nil
        }
    }

    private func readHolder(_ deviceID: DeviceID) -> DeviceHolder? {
        readHolderFile(path(deviceID, "holder.json"))
    }

    private func readHeartbeatHolder(_ deviceID: DeviceID) -> DeviceHolder? {
        readHolderFile(path(deviceID, "heartbeat.holder.json"))
    }

    private func readHolderFile(_ file: String) -> DeviceHolder? {
        guard let data = FileManager.default.contents(atPath: file) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(DeviceHolder.self, from: data)
        } catch {
            logger.debug("Unreadable device holder", ["path": .private(file), "error": .error(error)])
            return nil
        }
    }

    /// Whether some process holds the device's lock. A fresh descriptor conflicts even with this
    /// process's own hold, so the caller tells "mine" apart by the holder file.
    private func isLocked(_ deviceID: DeviceID) -> Bool {
        Self.isLocked(atPath: path(deviceID, "lock"))
    }

    private func isHeartbeatLocked(_ deviceID: DeviceID) -> Bool {
        Self.isLocked(atPath: path(deviceID, "heartbeat.lock"))
    }

    private static func isLocked(atPath lockPath: String) -> Bool {
        let descriptor = open(lockPath, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            flock(descriptor, LOCK_UN)
            return false
        }
        return true
    }

    private func ensureDirectory() throws {
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            logger.debug("Could not create the shared device owners folder", ["error": .error(error)])
            throw TrailError(
                code: .internal,
                message: "Could not create the shared device owners folder.",
                details: [.init(key: "cause", value: String(describing: error))]
            )
        }
    }

    private func write(_ value: some Encodable, to file: String) {
        do {
            let data = try JSONEncoder().encode(value)
            try data.write(to: URL(fileURLWithPath: file), options: [.atomic])
        } catch {
            logger.debug("Could not write an ownership file", ["path": .private(file), "error": .error(error)])
        }
    }

    private func remove(_ file: String) {
        do {
            try FileManager.default.removeItem(atPath: file)
        } catch CocoaError.fileNoSuchFile {
            return
        } catch {
            logger.debug("Could not remove an ownership file", ["path": .private(file), "error": .error(error)])
        }
    }

    private func path(_ deviceID: DeviceID, _ suffix: String) -> String {
        let name = deviceID.rawValue.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }
        return directory.appendingPathComponent("\(String(name)).\(suffix)").path
    }
}

/// A change counter that readers wait on: each reader keeps the generation it last saw, so a signal
/// that lands while it is busy is never lost (the next wait returns at once).
final class DirectoryChangeSignal: Sendable {
    private struct State {
        var generation: UInt64 = 0
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    }

    private let state = Mutex(State())

    func generation() -> UInt64 {
        state.withLock { $0.generation }
    }

    func signal() {
        let woken = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.generation &+= 1
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in woken { waiter.resume() }
    }

    /// Returns the current generation once it differs from `seen`, or after `timeoutNanoseconds`
    /// whichever comes first; `nil` when the caller was cancelled.
    func wait(after seen: UInt64, timeoutNanoseconds: UInt64) async -> UInt64? {
        let id = UUID()
        let timer = Mutex<Task<Void, Never>?>(nil)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let immediately = state.withLock { state -> Bool in
                    // Checked under the lock: a cancel that raced ahead of this registration has
                    // already set the flag, so its (empty) wake is not the only chance to resume.
                    if state.generation != seen || Task.isCancelled { return true }
                    state.waiters[id] = continuation
                    return false
                }
                if immediately {
                    continuation.resume()
                    return
                }
                // Started only once the waiter is registered, so a timeout that fires at once
                // (zero or 1 ms) always finds it.
                let task = Task { [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: timeoutNanoseconds)
                    } catch {
                        // Task.sleep throws only CancellationError: the wait ended first, nothing to time out.
                        return
                    }
                    self?.wake(id)
                }
                timer.withLock { $0 = task }
            }
        } onCancel: {
            self.wake(id)
        }
        timer.withLock { $0?.cancel() }
        if Task.isCancelled { return nil }
        return generation()
    }

    private func wake(_ id: UUID) {
        let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
        waiter?.resume()
    }
}

private final class FileDeviceOwnership: DeviceOwnership, @unchecked Sendable {
    private let descriptor: Mutex<Int32?>
    private let onRelease: @Sendable () -> Void

    init(descriptor: Int32, onRelease: @escaping @Sendable () -> Void) {
        self.descriptor = Mutex(descriptor)
        self.onRelease = onRelease
    }

    func release() {
        guard let descriptor = descriptor.withLock({ value -> Int32? in
            defer { value = nil }
            return value
        }) else { return }
        // Who held it goes first: a reader that finds the lock free must not read a stale holder.
        onRelease()
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    deinit {
        release()
    }
}
