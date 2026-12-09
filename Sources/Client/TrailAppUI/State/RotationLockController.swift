import Foundation
import Observation
import TrailClient
import TrailLogging

/// "Girar automaticamente" of a physical device, live: the rotate group's lock toggle and the
/// Info toggle read and change it here. Turning the device from Trail locks the rotation (the
/// sensor would undo the turn); the state says so, and whether Trail owes the user its undoing.
@MainActor
@Observable
public final class RotationLockController {
    /// nil until read, and on a device without the setting.
    public private(set) var state: DeviceRotationLockState? {
        didSet { if state != oldValue { onStateChange?() } }
    }
    /// The workspace settles a turn it asked for when the lock reports it.
    @ObservationIgnored public var onStateChange: (@MainActor () -> Void)?
    /// The workspace shows a change the device refused or could not take, as the other controls do.
    /// The raw error: each app maps it to its own presentation.
    @ObservationIgnored public var onFailure: (@MainActor (any Error) -> Void)?
    /// A change on its way: the toggles show it at once and stay put until the device answers.
    public private(set) var pendingAutomatic: Bool?
    /// Bumped per change: only the latest change's task may clear `pendingAutomatic`.
    @ObservationIgnored private var changeGeneration: UInt64 = 0

    private let deviceID: String
    private let service: any RotationLockServicing
    @ObservationIgnored private var followTask: Task<Void, Never>?
    @ObservationIgnored private var changeTask: Task<Void, Never>?

    public init(deviceID: String, service: any RotationLockServicing) {
        self.deviceID = deviceID
        self.service = service
    }

    /// Whether the rotation follows the sensor, as the toggles show it.
    public var automatic: Bool? { pendingAutomatic ?? state?.automatic }

    public func start() {
        guard followTask == nil else { return }
        followTask = Task { [weak self] in await self?.follow() }
    }

    public func stop() {
        followTask?.cancel()
        followTask = nil
        changeTask?.cancel()
        changeTask = nil
        state = nil
        pendingAutomatic = nil
    }

    public func setAutomatic(_ automatic: Bool) {
        guard state != nil, self.automatic != automatic else { return }
        pendingAutomatic = automatic
        changeTask?.cancel()
        changeGeneration &+= 1
        let generation = changeGeneration
        changeTask = Task { [weak self, deviceID, service] in
            do {
                let read = try await service.setRotationLock(deviceID: deviceID, automatic: automatic)
                guard let self, !Task.isCancelled else { return }
                state = read
            } catch is CancellationError {
                AppUILog.state.debug("Rotation lock change cancelled device=\(deviceID, privacy: .id)")
            } catch {
                AppUILog.state.error(
                    "Rotation lock change failed device=\(deviceID, privacy: .id) automatic=\(automatic, privacy: .public) code=\(error: error)"
                )
                // The toggles go back to what the device holds (`pendingAutomatic` clears below).
                if !Task.isCancelled { self?.onFailure?(error) }
            }
            guard let self, generation == changeGeneration else { return }
            pendingAutomatic = nil
        }
    }

    private func follow() async {
        do {
            for try await observed in await service.observeRotationLock(deviceID: deviceID) {
                try Task.checkCancellation()
                switch observed {
                case let .value(.success(read)):
                    state = read
                case let .value(.failure(error)):
                    // A device without the setting, or a read that failed: nothing to show.
                    AppUILog.state.debug(
                        "Rotation lock unreadable device=\(self.deviceID, privacy: .id) code=\(error: error)"
                    )
                    state = nil
                case let .stale(error):
                    AppUILog.state.debug(
                        "Rotation lock observation stale device=\(self.deviceID, privacy: .id) code=\(error: error)"
                    )
                case .current, .gap:
                    continue
                }
            }
        } catch is CancellationError {
            AppUILog.state.debug("Rotation lock observation cancelled device=\(self.deviceID, privacy: .id)")
        } catch {
            AppUILog.state.debug(
                "Rotation lock observation ended device=\(self.deviceID, privacy: .id) code=\(error: error)"
            )
        }
    }
}
