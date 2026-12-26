#if DEBUG
import Foundation
import TrailAppUI
import TrailClient
import TrailMedia
import TrailMirror

extension MobileDeviceWorkspace {
    /// A sample device's state that the scenario sets and no Mac feeds (DEBUG States). A workspace
    /// that has one has no Mac: nothing goes out.
    struct SampleSetup {
        var rotationLock: DeviceRotationLockState?
        /// A surface over the device that this client cannot feed yet.
        var surface: DeviceSurface?
        /// A Scenario's Run on the device, one state after the other.
        var scenarioRuns: [TrailScenarioRunResult] = []
        /// A cable notice held on screen for the capture (the real one leaves by itself).
        var cable: DeviceCableEvent.Kind?
        /// The sample shells of `-TrailMobileSampleFrames`, one file per sample device id.
        var frames: DeviceFrameLibrary?
        /// The pose a sample foldable shows.
        var pose: FoldPoseName = .open
        /// "Turn On Wi-Fi Connection" worked, so the sample device says it is on.
        var wifiConnectionTurnedOn: @MainActor () -> Void = {}
    }

    static func isMirrorRung(_ surface: DeviceSurface) -> Bool {
        switch surface {
        case .connecting, .reconnecting, .mirrorLost, .mirrorTaken: true
        default: false
        }
    }

    /// What the ladder must read to show `surface`, a scenario's surface this client cannot feed
    /// from a Mac (sample data). The mirror's rungs show once the canvas pauses the mirror
    /// (`canvasMirrorIsDown`).
    static func sampleInput(for surface: DeviceSurface) -> DeviceSurfaceInput {
        switch surface {
        case .preparing: return DeviceSurfaceInput(power: .idle)
        case .hostUnreachable: return DeviceSurfaceInput(hostUnreachable: true, power: .ready)
        case .off: return DeviceSurfaceInput(power: .stopped)
        case .starting: return DeviceSurfaceInput(power: .starting)
        case .stopping: return DeviceSurfaceInput(power: .stopping)
        case .restarting: return DeviceSurfaceInput(power: .restarting)
        case .deleting: return DeviceSurfaceInput(power: .deleting)
        case .unavailable: return DeviceSurfaceInput(power: .unavailable)
        case let .workspaceFailed(failure): return DeviceSurfaceInput(power: .failed(failure))
        case let .physicalUnavailable(guidance):
            return DeviceSurfaceInput(
                power: .failed(DeviceSurfaceFailure(token: guidance.token, retryable: false)),
                physicalGuidance: guidance
            )
        case .takingOver: return DeviceSurfaceInput(power: .ready, isTakingOver: true)
        case let .connectedFree(route): return DeviceSurfaceInput(power: .notInUse(DeviceSurfaceUsage(state: .free, route: route)))
        case .usageOpening: return DeviceSurfaceInput(power: .notInUse(DeviceSurfaceUsage(state: .opening)))
        case .usageStopping: return DeviceSurfaceInput(power: .notInUse(DeviceSurfaceUsage(state: .stopping)))
        case .usageReconnecting: return DeviceSurfaceInput(power: .notInUse(DeviceSurfaceUsage(state: .reconnecting)))
        case let .usageFailed(code, reason):
            return DeviceSurfaceInput(power: .notInUse(DeviceSurfaceUsage(
                state: .failed,
                failureCode: code,
                failureReason: reason
            )))
        case .connecting: return DeviceSurfaceInput(power: .ready, mirror: .connecting)
        case let .reconnecting(attempt): return DeviceSurfaceInput(power: .ready, mirror: .reconnecting(attempt: attempt))
        case let .mirrorLost(failure): return DeviceSurfaceInput(power: .ready, mirror: failure.map { .failed($0) } ?? .closed)
        case .mirrorTaken:
            return DeviceSurfaceInput(
                power: .ready,
                mirror: .failed(DeviceSurfaceFailure(token: "sample", mediaSessionTaken: true))
            )
        case let .cameraPermissionRequired(denied):
            return DeviceSurfaceInput(
                power: .ready,
                mirror: .failed(DeviceSurfaceFailure(
                    token: "sample",
                    retryable: false,
                    cameraPermissionRequired: !denied,
                    cameraPermissionDenied: denied
                ))
            )
        case .preparingInput: return DeviceSurfaceInput(power: .probing)
        case let .inputUnavailable(failure): return DeviceSurfaceInput(power: .inputUnavailable(failure))
        }
    }
}

/// The controllers' services for a sample device: the rotation lock the scenario gives is read once
/// and changed in memory, no shell is resolved (the sample shells come from
/// `-TrailMobileSampleFrames` through the frame library), nobody else uses the device.
struct SampleDeviceService: DeviceServicing {
    /// nil: the device has no rotation setting (a simulator, an emulator, an iPhone).
    let rotationLock: DeviceRotationLockState?
    /// The Scenario that runs on the device, one state after the other.
    let scenarioRuns: [TrailScenarioRunResult]
    let wifiConnectionTurnedOn: @MainActor () -> Void

    init(_ setup: MobileDeviceWorkspace.SampleSetup) {
        rotationLock = setup.rotationLock
        scenarioRuns = setup.scenarioRuns
        wifiConnectionTurnedOn = setup.wifiConnectionTurnedOn
    }

    func observeScenarioRun(
        deviceID _: String
    ) async -> AsyncThrowingStream<AppObserved<TrailScenarioRunResult>, any Error> {
        AsyncThrowingStream { continuation in
            for run in scenarioRuns { continuation.yield(.value(run)) }
            // Open, as a Mac's topic is: the last state stays on screen.
        }
    }

    func setRotationLock(deviceID _: String, automatic: Bool) async throws -> DeviceRotationLockState {
        DeviceRotationLockState(automatic: automatic, changedByTrail: false, lockedTurns: automatic ? nil : 0)
    }

    func observeRotationLock(
        deviceID _: String
    ) async -> AsyncThrowingStream<AppObserved<Result<DeviceRotationLockState, any Error>>, any Error> {
        let reading: Result<DeviceRotationLockState, any Error> = if let rotationLock {
            .success(rotationLock)
        } else {
            .failure(TrailClientError(code: .capabilityUnavailable, message: "The rotation lock is unavailable."))
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.value(reading))
            continuation.finish()
        }
    }

    func resolveDeviceFrame(deviceID _: String) async throws -> MirrorDeviceFrame {
        throw TrailClientError(code: .capabilityUnavailable, message: "Sample data has no computer to resolve a shell.")
    }

    func useDeviceOverWifi(deviceID _: String) async throws {
        await wifiConnectionTurnedOn()
    }

    func restartADBServer() async throws {}
}
#endif
