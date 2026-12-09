import Observation
import TrailLogging
import TrailMedia
import TrailMirror

/// Where the lookup of a device's shell stands.
public enum DeviceFramePresentationState: Hashable, Sendable {
    case idle
    case loading
    case ready(MirrorDeviceFrame)
    /// The daemon could not resolve a shell (the cause is in the debug log).
    case unavailable
}

/// Keeps the shell (frame) of one device: resolves it, remembers it, and resolves it again when
/// the daemon downloads the art it lacked.
@MainActor
@Observable
public final class DeviceFrameController {
    public private(set) var state: DeviceFramePresentationState = .idle

    private let deviceID: String
    private let service: any DeviceFrameServicing
    private var task: Task<Void, Never>?
    private var taskGeneration: UInt64 = 0
    /// Follows the `deviceArt` topic while the controller is in use (see `followDeviceArt`).
    @ObservationIgnored private var artTask: Task<Void, Never>?
    /// Bumped on every `deviceArt` value; a resolve that failed while it moved retries once.
    @ObservationIgnored private var artRevision: UInt64 = 0

    private let library: DeviceFrameLibrary
    /// Called after each frame the daemon resolved, and when downloaded shell art lands: a model
    /// built from an Android device's art can be loaded from then on.
    @ObservationIgnored private let onResolved: (() -> Void)?

    public init(
        deviceID: String,
        service: any DeviceFrameServicing,
        library: DeviceFrameLibrary = DeviceFrameLibrary(),
        onResolved: (() -> Void)? = nil
    ) {
        self.deviceID = deviceID
        self.service = service
        self.library = library
        self.onResolved = onResolved
        // A known device shows its shell on the very first render; `refresh` only revalidates.
        self.frame = library.frame(for: deviceID)
    }

    /// The last resolved shell stays on screen while a newer one loads or fails: the daemon
    /// answers with the portrait shell when no Session exists, so a device never shows a bare
    /// screen between stopped, booting and live.
    public private(set) var frame: MirrorDeviceFrame?

    /// The shell resolved for the device while it is not live (stopped or booting), which gives
    /// the posture it rests in: the one it boots in (an AVD's hinge default) without a Session, the
    /// Session's own with one. Never `frame`, which may be remembered from when it ran (folded).
    public enum RestShell: Hashable {
        /// Not asked for since the device last left the live screen.
        case none
        case resolving
        /// Resolved; the panel it shows (nil for a device that does not fold).
        case resolved(FoldPanel?)
        case unavailable
    }

    public private(set) var restShell: RestShell = .none
    /// The resolve in flight was asked for with the device not live (`refresh(atRest:)`).
    @ObservationIgnored private var resolvingForRest = false

    /// A lookup for this device has finished (a shell or none): a later one (a turn, new art)
    /// is not the first, so a device without a shell keeps its bare screen while it runs.
    public private(set) var hasSettled = false

    /// No shell has resolved yet and one is being looked up (or will be).
    public var isResolvingFirstFrame: Bool {
        guard frame == nil, !hasSettled else { return false }
        switch state {
        case .idle, .loading: return true
        case .ready, .unavailable: return false
        }
    }

    /// `atRest`: the device is not live now (stopped or booting), so the shell resolved gives its
    /// resting posture (`restShell`); any other refresh forgets it.
    public func refresh(atRest: Bool = false) {
        resolvingForRest = atRest
        restShell = atRest ? .resolving : .none
        followDeviceArt()
        resolve()
    }

    private func resolve() {
        taskGeneration &+= 1
        let generation = taskGeneration
        task?.cancel()
        state = .loading
        task = Task { [weak self] in
            await self?.load(generation: generation)
        }
    }

    public func invalidate() {
        resolvingForRest = false
        restShell = .none
        taskGeneration &+= 1
        task?.cancel()
        task = nil
        state = .loading
    }

    public func stop() async {
        artTask?.cancel()
        artTask = nil
        resolvingForRest = false
        restShell = .none
        taskGeneration &+= 1
        let stopGeneration = taskGeneration
        let acceptedTask = task
        acceptedTask?.cancel()
        await acceptedTask?.value
        guard taskGeneration == stopGeneration else { return }
        task = nil
        state = .idle
    }

    /// Resolving an Android device without a local skin starts the art's download on the daemon
    /// and answers without the shell; the daemon pushes the art's arrival (`deviceArt`), and then a
    /// missing frame is resolved again and the fold model retried. The snapshot counts too: the art
    /// may have landed before the subscription opened. A follow that ends is opened again by the
    /// next `refresh`.
    private func followDeviceArt() {
        guard artTask == nil else { return }
        artTask = Task { [weak self, service] in
            do {
                for try await observed in await service.observeDeviceArt() {
                    guard case .value = observed else { continue }
                    self?.artChanged()
                }
            } catch is CancellationError {
                AppUILog.frame.debug("Device art observation cancelled")
            } catch {
                AppUILog.frame.debug("Device art observation ended code=\(error: error)")
            }
            self?.artTask = nil
        }
    }

    private func artChanged() {
        artRevision &+= 1
        // A resolve in flight sees the new art itself, or retries when it fails (`load`).
        switch state {
        case .unavailable, .idle:
            AppUILog.frame.debug("Device art changed; frame resolved again device=\(self.deviceID, privacy: .id)")
            resolve()
        case .loading:
            break
        case .ready:
            onResolved?()
        }
    }

    private func load(generation: UInt64) async {
        let artAtStart = artRevision
        defer {
            if taskGeneration == generation {
                task = nil
            }
        }
        do {
            let frame = try await service.resolveDeviceFrame(deviceID: deviceID)
            try Task.checkCancellation()
            guard taskGeneration == generation else { return }
            self.frame = frame
            library.store(frame, for: deviceID)
            state = .ready(frame)
            hasSettled = true
            if resolvingForRest { restShell = .resolved(frame.screenGeometry.foldPanel) }
            onResolved?()
        } catch is CancellationError {
            AppUILog.frame.debug(
                "Device frame resolution cancelled device=\(self.deviceID, privacy: .id)"
            )
        } catch {
            guard taskGeneration == generation else { return }
            state = .unavailable
            hasSettled = true
            if artRevision != artAtStart {
                // The retry keeps resolving for the same device state (`resolvingForRest`).
                // Art landed while this resolve read the configuration without it.
                AppUILog.frame.debug("Device art landed during the frame resolve; retrying device=\(self.deviceID, privacy: .id)")
                resolve()
                return
            }
            if resolvingForRest { restShell = .unavailable }
            AppUILog.frame.debug(
                "Device frame unavailable device=\(self.deviceID, privacy: .id) code=\(error: error)"
            )
        }
    }
}
