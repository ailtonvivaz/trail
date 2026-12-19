import Synchronization
import TrailRuntime
import TrailTools

/// A source outlives the command that selected it. The caller's finite lease enforces
/// agent control on every change. A daemon lease keeps the simulator session alive
/// without indefinitely reserving the device for the last agent.
actor DaemonMicrophoneSessions {
    private struct Hold {
        let handle: SessionHandle
        let boot: String?
        let watch: Task<Void, Never>
    }

    private let service: DaemonRuntimeService
    private let controller: MicrophoneController
    private var holds: [DeviceID: Hold] = [:]
    private var idleWatches: [DeviceID: Task<Void, Never>] = [:]
    private var opening: Set<DeviceID> = []
    private var interrupted: Set<DeviceID> = []
    private var closed = false

    init(service: DaemonRuntimeService, controller: MicrophoneController) {
        self.service = service
        self.controller = controller
    }

    func set(_ selection: MicrophoneSelection, using access: DeviceSessionAccess) async throws -> MicrophoneState {
        let deviceID = access.deviceID
        guard !closed else { throw CancellationError() }
        guard opening.insert(deviceID).inserted else {
            throw TrailError(code: .claimConflict, message: "The microphone source is changing. Try again.", retryable: true)
        }
        idleWatches.removeValue(forKey: deviceID)?.cancel()
        defer {
            opening.remove(deviceID)
            interrupted.remove(deviceID)
            if let hold = holds[deviceID] { watchForRelease(hold.handle) }
        }
        if selection.source == "off" {
            let state = try await controller.set(selection, using: access)
            if let hold = holds.removeValue(forKey: deviceID) {
                hold.watch.cancel()
                await hold.handle.close()
            }
            return state
        }
        let isNew = holds[deviceID] == nil
        if isNew {
            let generations = service.sessionGenerations(deviceID: deviceID)
            let opened = try await service.openSession(
                deviceID: deviceID,
                owner: SessionOwnerRequest(
                    clientKind: .daemon, clientInstanceID: service.daemonBootID,
                    operation: "tools.microphone.hold", correlationID: access.sessionID
                )
            )
            guard !closed, !interrupted.contains(deviceID), opened.snapshot.sessionID == access.sessionID,
                  opened.snapshot.generation == access.generation else {
                await opened.handle.close()
                throw CancellationError()
            }
            let watch = Task { [weak self] in
                for await event in generations {
                    if case let .ending(sessionID, generation) = event,
                       sessionID == access.sessionID, generation == access.generation {
                        await self?.retire(opened.handle)
                        return
                    }
                }
            }
            holds[deviceID] = Hold(handle: opened.handle, boot: opened.snapshot.bootIdentity, watch: watch)
        }
        guard let hold = holds[deviceID], hold.handle.access.sessionID == access.sessionID,
              hold.handle.access.generation == access.generation else {
            throw TrailError(code: .sessionStale, message: "The microphone session ended. Try again.", retryable: true)
        }
        do {
            return try await controller.set(selection, using: access)
        } catch {
            if isNew { await stop(deviceID: deviceID, endingSession: false) }
            throw error
        }
    }

    // The user can change the simulator's input outside Trail. Subscribe after each
    // mutation so the initial snapshot also covers a release during selection.
    private func watchForRelease(_ handle: SessionHandle) {
        let id = handle.access.deviceID
        idleWatches[id] = Task { [weak self, controller] in
            for await state in await controller.changes(deviceID: id) {
                guard !Task.isCancelled else { return }
                if state.source == "off" {
                    await self?.releaseIdle(handle)
                    return
                }
            }
        }
    }

    private func releaseIdle(_ handle: SessionHandle) async {
        let id = handle.access.deviceID
        guard !Task.isCancelled, holds[id]?.handle === handle else { return }
        idleWatches[id] = nil
        holds.removeValue(forKey: id)?.watch.cancel()
        await handle.close()
    }

    private func retire(_ handle: SessionHandle) async {
        let deviceID = handle.access.deviceID
        guard holds[deviceID]?.handle === handle else { return }
        await stop(deviceID: deviceID)
    }

    func stop(deviceID: DeviceID, endingSession: Bool = true) async {
        if opening.contains(deviceID) { interrupted.insert(deviceID) }
        idleWatches.removeValue(forKey: deviceID)?.cancel()
        guard let hold = holds.removeValue(forKey: deviceID) else { return }
        hold.watch.cancel()
        await controller.stop(deviceID: deviceID, endingSession: endingSession)
        await hold.handle.close()
    }

    func devicesObserved(_ snapshot: DeviceDiscoverySnapshot) async {
        for device in snapshot.devices {
            guard let hold = holds[device.deviceID] else { continue }
            if device.observedState == .stopped {
                await stop(deviceID: device.deviceID)
            } else if device.observedState == .started, let before = hold.boot,
                      let now = device.bootIdentity, before != now {
                await stop(deviceID: device.deviceID)
            }
        }
    }

    func shutdown() async {
        closed = true
        await controller.shutdown()
        for deviceID in Array(holds.keys) { await stop(deviceID: deviceID) }
    }
}

/// The microphone callback writes synchronously so a stop arriving immediately after a
/// source change cannot close the video before that event reaches its timeline.
final class DaemonMicrophoneTimelines: Sendable {
    private let timelines = Mutex<[DeviceID: ScreenVideoTimeline]>([:])

    func replace(with next: [DeviceID: ScreenVideoTimeline]) {
        timelines.withLock { $0 = next }
    }

    func append(_ event: MicrophoneEvent, deviceID: DeviceID, at now: UInt64) {
        guard let timeline = timelines.withLock({ $0[deviceID] }) else { return }
        timeline.append(ScreenVideoEvent(t: timeline.offset(now), kind: .microphone, microphone: event))
    }
}

extension HostReadinessProbe {
    func checkingMicrophone(permission: String?) throws -> Self {
        guard environment == .simulator, let permission,
              ["notDetermined", "denied", "restricted"].contains(permission) else { return self }
        let message = permission == "notDetermined"
            ? "Choose the Mac microphone as the source to request access."
            : "Allow microphone access in System Settings to use the Mac microphone."
        let check = try ReadinessCheck(
            code: "host_microphone",
            status: .attention,
            diagnostic: SafeDiagnostic(
                code: "microphone_permission",
                message: message,
                fields: [.init(key: "authorization", value: permission)]
            )
        )
        return try Self(
            adapterID: adapterID, platform: platform, environment: environment, status: status,
            availableDeviceCount: availableDeviceCount, diagnostic: diagnostic, setupReason: setupReason,
            toolchain: toolchain, shellFrameAdvisories: shellFrameAdvisories,
            hostChecks: hostChecks + [check], physicalDevices: physicalDevices
        )
    }
}
