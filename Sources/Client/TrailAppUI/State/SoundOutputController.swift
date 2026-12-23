import Foundation
import Observation
import TrailClient
import TrailLogging

/// A device's sound on the Mac: the daemon's `soundOutput` topic and its changes. The same daemon calls
/// back the CLI (`trail sound`) and the MCP (`get_sound_output`/`set_sound_output`).
public protocol SoundOutputServicing: Sendable {
    func observeSoundOutput(deviceID: String) async -> AsyncThrowingStream<AppObserved<SoundOutputState>, any Error>
    func changeSoundOutput(_ change: SoundOutputChange, deviceID: String) async throws -> SoundOutputState
}

extension SoundOutputServicing {
    /// Services without a sound output: the stream ends at once and every change fails.
    public func observeSoundOutput(
        deviceID _: String
    ) async -> AsyncThrowingStream<AppObserved<SoundOutputState>, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    public func changeSoundOutput(_: SoundOutputChange, deviceID _: String) async throws -> SoundOutputState {
        throw TrailClientError(code: .capabilityUnavailable, message: "Sound output is unavailable.")
    }
}

/// Where one device plays on the Mac, live: the pill under the device, its menus and Info read and
/// change it here. When it shows is the daemon's answer (`SoundOutputState.showsControl`).
@MainActor
@Observable
public final class SoundOutputController {
    /// As last reported, without its level: that one changes many times a second, and only the wave reads it.
    public private(set) var state: SoundOutputState?
    /// The sound's peak now; nil while it cannot be measured.
    public private(set) var level: Double?
    /// The mute asked for, while the daemon applies it.
    public private(set) var pendingMuted: Bool?
    /// The output asked for, while the daemon applies it.
    public private(set) var pendingOutput: String?
    /// The choice for agents asked for, while the daemon applies it.
    public private(set) var pendingMuteForAgents: Bool?
    /// Silence needs the audio driver: the app offers to install it.
    @ObservationIgnored public var onNeedsDriver: (@MainActor () -> Void)?
    @ObservationIgnored public var onFailure: (@MainActor (any Error) -> Void)?

    private let deviceID: String
    private let service: any SoundOutputServicing
    @ObservationIgnored private var followTask: Task<Void, Never>?
    @ObservationIgnored private var changeTask: Task<Void, Never>?
    /// Bumped per change: only the latest one clears what is pending.
    @ObservationIgnored private var changeGeneration: UInt64 = 0

    public init(deviceID: String, service: any SoundOutputServicing) {
        self.deviceID = deviceID
        self.service = service
    }

    // MARK: Derived

    /// The device has a sound output to choose.
    public var isAvailable: Bool { state.map { $0.unsupportedReason == nil } ?? false }

    /// Nobody hears the device, as the controls show it.
    public var isSilent: Bool { pendingMuted ?? (state?.silence != nil) }

    public var showsControl: Bool { isAvailable && state?.showsControl == true }

    // MARK: Lifecycle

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
        level = nil
        pendingMuted = nil
        pendingOutput = nil
        pendingMuteForAgents = nil
    }

    // MARK: Actions

    public func setMuted(_ muted: Bool) {
        guard let state, isAvailable, isSilent != muted else { return }
        guard !muted || !state.needsDriver else {
            onNeedsDriver?()
            return
        }
        pendingMuted = muted
        send(.muted(muted))
    }

    public func setOutput(_ output: String) {
        guard isAvailable else { return }
        pendingOutput = output
        send(.output(output))
    }

    public func setMuteForAgents(_ mute: Bool) {
        guard let state, isAvailable else { return }
        guard !mute || !state.needsDriver else {
            onNeedsDriver?()
            return
        }
        pendingMuteForAgents = mute
        send(.muteForAgents(mute))
    }

    private func send(_ change: SoundOutputChange) {
        changeTask?.cancel()
        changeGeneration &+= 1
        let generation = changeGeneration
        changeTask = Task { [weak self, deviceID, service] in
            do {
                let read = try await service.changeSoundOutput(change, deviceID: deviceID)
                guard let self, !Task.isCancelled else { return }
                receive(read)
            } catch is CancellationError {
                AppUILog.state.debug("Sound output change cancelled device=\(deviceID, privacy: .id)")
            } catch {
                AppUILog.state.error(
                    "Sound output change failed device=\(deviceID, privacy: .id) code=\(error: error)"
                )
                if !Task.isCancelled { self?.onFailure?(error) }
            }
            guard let self, generation == changeGeneration else { return }
            pendingMuted = nil
            pendingOutput = nil
            pendingMuteForAgents = nil
        }
    }

    private func receive(_ read: SoundOutputState) {
        if level != read.level { level = read.level }
        let quiet = read.withoutLevel
        if state != quiet { state = quiet }
    }

    private func follow() async {
        do {
            for try await observed in await service.observeSoundOutput(deviceID: deviceID) {
                try Task.checkCancellation()
                switch observed {
                case let .value(read): receive(read)
                case let .stale(error):
                    AppUILog.state.debug(
                        "Sound output observation stale device=\(self.deviceID, privacy: .id) code=\(error: error)"
                    )
                case .current, .gap: continue
                }
            }
        } catch is CancellationError {
            AppUILog.state.debug("Sound output observation cancelled device=\(self.deviceID, privacy: .id)")
        } catch {
            AppUILog.state.debug(
                "Sound output observation ended device=\(self.deviceID, privacy: .id) code=\(error: error)"
            )
        }
    }
}

private extension SoundOutputState {
    var withoutLevel: Self {
        Self(
            deviceID: deviceID, unsupportedReason: unsupportedReason, needsDriver: needsDriver, output: output, outputName: outputName,
            outputAvailable: outputAvailable, muted: muted, muteForAgents: muteForAgents, silence: silence, agentUsing: agentUsing, recentAgent: recentAgent, played: played,
            showsControl: showsControl, outputs: outputs, defaultOutput: defaultOutput
        )
    }
}
