import Darwin
import Foundation
import Synchronization
import TrailLogging
import TrailRuntime
import TrailTools

/// Each selection has its own inbox. An old app or a late callback cannot finish a replacement.
public actor IOSSimulatorMicrophoneProvider: MicrophoneProvider {
    private struct Configuration: Encodable {
        let applicationId: String
        let source: String
        let loop: Bool
        let directory: String
    }

    private struct Capture {
        let writer: SimulatorMicrophoneWriter
        let session: HostMicrophoneCapture

        func stop() {
            writer.close()
            session.stop()
        }
    }

    private struct Input {
        let directory: URL
        let onEvent: @Sendable (MicrophoneProviderEvent) -> Void
        let usesHost: Bool
        let recordingID = UUID()
        var monitor: DispatchSourceFileSystemObject?
        var process: DispatchSourceProcess?
        var prepared: HostMicrophoneCapture.Prepared?
        var capture: Capture?
        var pid: pid_t?
        var paused = false

        func close() {
            monitor?.cancel()
            process?.cancel()
            capture?.stop()
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                IOSSimulatorMicrophoneProvider.logger.debug("Could not remove microphone input: \(error: error)")
            }
        }
    }

    private static let logger = TrailLogger(.ios, "microphone")
    private let hooks: IOSSimulatorHooksCoordinator
    private var inputs: [DeviceID: Input] = [:]
    private var owners: [DeviceID: HookOwnerIdentity] = [:]

    public init(hooks: IOSSimulatorHooksCoordinator) {
        self.hooks = hooks
    }

    public nonisolated var permission: String { MicrophoneAudio.permission }

    public nonisolated func supportedSources(for deviceID: DeviceID) -> [String] {
        deviceID.namespace == .iOSSimulator ? ["silence", "host", "file", "speech"] : []
    }

    public func set(
        _ selection: MicrophoneSelection,
        using access: DeviceSessionAccess,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) async throws {
        let id = access.deviceID
        guard id.namespace == .iOSSimulator, let app = selection.applicationID,
              try await access.listApplications().applications.contains(where: { $0.applicationID == app && !$0.isSystem })
        else {
            throw TrailError(code: .invalidArgument, message: "Choose an installed simulator app.")
        }

        let owner = HookOwnerIdentity(sessionID: access.sessionID, generation: access.generation)
        let directory = hooks.microphoneHooksDirectory(for: id.nativeIdentifier)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        var input = Input(directory: directory, onEvent: onEvent, usesHost: selection.source == "host")
        do {
            let url = directory.appendingPathComponent("input")
            switch selection.source {
            case "host":
                guard mkfifo(url.path, 0o600) == 0 else { throw Self.inputError }
                input.prepared = try await MicrophoneAudio.prepareHost()
            case "file":
                try await MicrophoneAudio.file(path: selection.path ?? "").write(to: url)
            case "speech":
                try await MicrophoneAudio.speech(
                    text: selection.text ?? "", voice: selection.voice, language: selection.language
                ).write(to: url)
            case "silence": break
            default: throw Self.inputError
            }
            try Task.checkCancellation()
            if selection.source != "silence" {
                let fd = open(directory.path, O_EVTONLY | O_CLOEXEC)
                guard fd >= 0 else { throw Self.inputError }
                let monitor = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd, eventMask: .write, queue: .global(qos: .userInitiated)
                )
                monitor.setCancelHandler { Darwin.close(fd) }
                monitor.setEventHandler { [weak self] in
                    Task { await self?.readMarkers(id, directory) }
                }
                monitor.resume()
                input.monitor = monitor
            }
            let config = Configuration(
                applicationId: app, source: selection.source, loop: selection.loop == true, directory: directory.path
            )
            try await hooks.activateMicrophone(
                nativeIdentifier: id.nativeIdentifier, owner: owner, applicationID: app,
                config: JSONEncoder().encode(config)
            )
        } catch {
            input.close()
            throw error
        }
        inputs.updateValue(input, forKey: id)?.close()
        owners[id] = owner
        readMarkers(id, directory)
    }

    private static var inputError: TrailError {
        TrailError(code: .capabilityUnavailable, message: "Could not prepare the simulator microphone.")
    }

    private func readMarkers(_ id: DeviceID, _ directory: URL, exited: UUID? = nil) {
        guard var input = inputs[id], input.directory == directory else { return }
        if let exited, input.recordingID != exited { return }
        if input.pid == nil {
            guard let data = FileManager.default.contents(atPath: directory.appendingPathComponent("started").path),
                  let pid = Int32(String(decoding: data, as: UTF8.self)), pid > 0 else { return }
            input.pid = pid
            let process = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
            let recordingID = input.recordingID
            process.setEventHandler { [weak self] in
                Task { await self?.readMarkers(id, directory, exited: recordingID) }
            }
            input.process = process
            inputs[id] = input
            input.onEvent(.started)
            process.resume()
        }
        guard let pid = input.pid else { return }
        let alive = exited == nil && (!input.usesHost || input.capture != nil ||
            IOSSimulatorHostProcess.isAlive(Int(pid), nativeIdentifier: id.nativeIdentifier))
        switch SimulatorMicrophoneReader.state(in: directory, processAlive: alive, usesHost: input.usesHost) {
        case let .finished(duration):
            finish(id, directory, event: .finished(duration: duration))
            return
        case .failed:
            finish(id, directory, event: .failed)
            return
        case .paused:
            guard !input.paused else { return }
            input.capture?.stop()
            inputs[id]?.capture = nil
            inputs[id]?.paused = true
            input.onEvent(.paused)
            return
        case .ready:
            if input.usesHost && input.capture == nil {
                let writer = SimulatorMicrophoneWriter(directory: directory)
                do {
                    let session = try MicrophoneAudio.startHost(
                        prepared: input.prepared,
                        onFailure: { [weak self] in
                            guard writer.close() else { return }
                            Task { await self?.captureEnded(id, directory, writer: writer, failed: true) }
                        },
                        onPCM: { [weak self] data in
                            if writer.send(data) == .readerLost {
                                Task { await self?.captureEnded(id, directory, writer: writer, failed: false) }
                            }
                        }
                    )
                    inputs[id]?.prepared = nil
                    inputs[id]?.capture = Capture(writer: writer, session: session)
                    if input.paused {
                        inputs[id]?.paused = false
                        input.onEvent(.resumed)
                    }
                } catch {
                    writer.close()
                    Self.logger.debug("Could not start microphone capture: \(error: error)")
                    finish(id, directory, event: .failed)
                    return
                }
            }
        }
        if let data = FileManager.default.contents(atPath: directory.appendingPathComponent("level").path),
                  let peak = Double(String(decoding: data, as: UTF8.self)) {
            input.onEvent(.level(peak))
        }
    }

    private func captureEnded(_ id: DeviceID, _ directory: URL, writer: SimulatorMicrophoneWriter, failed: Bool) {
        guard let capture = inputs[id]?.capture, capture.writer === writer else { return }
        capture.stop()
        inputs[id]?.capture = nil
        if failed {
            finish(id, directory, event: .failed)
        } else {
            // Pause and resume can be coalesced into a single directory notification.
            // Recheck now in case it arrived before the old writer reported the loss.
            readMarkers(id, directory)
        }
    }

    private func finish(_ id: DeviceID, _ directory: URL, event: MicrophoneProviderEvent) {
        guard let input = inputs[id], input.directory == directory else { return }
        if input.usesHost, case .finished = event {
            input.process?.cancel()
            input.capture?.stop()
            do {
                try SimulatorMicrophoneReader.prepareNextRecording(in: directory)
                inputs[id] = Input(
                    directory: directory, onEvent: input.onEvent, usesHost: true, monitor: input.monitor
                )
                input.onEvent(event)
            } catch {
                Self.logger.debug("Could not reset microphone input: \(error: error)")
                inputs[id] = nil
                input.close()
                input.onEvent(.failed)
            }
            return
        }
        inputs[id] = nil
        input.close()
        input.onEvent(event)
    }

    public func stop(deviceID: DeviceID) async throws {
        inputs.removeValue(forKey: deviceID)?.close()
        guard let owner = owners[deviceID] else { return }
        try await hooks.deactivateMicrophone(nativeIdentifier: deviceID.nativeIdentifier, owner: owner)
        owners[deviceID] = nil
    }
}

enum SimulatorMicrophoneReader: Equatable {
    case ready, paused, failed, finished(Double)

    // The hook waits for the start marker to disappear. Replace the pipe before
    // releasing it so the next recording can never inherit buffered samples.
    static func prepareNextRecording(in directory: URL) throws {
        let path = directory.appendingPathComponent("input").path
        guard unlink(path) == 0, mkfifo(path, 0o600) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        for marker in ["level", "paused", "finished", "started"] {
            if unlink(directory.appendingPathComponent(marker).path) != 0 && errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    static func state(in directory: URL, processAlive: Bool, usesHost: Bool = true) -> Self {
        if let data = FileManager.default.contents(atPath: directory.appendingPathComponent("finished").path),
           let duration = Double(String(decoding: data, as: UTF8.self)), duration.isFinite, duration >= 0 {
            return .finished(duration)
        }
        guard processAlive else { return .failed }
        guard usesHost else { return .ready }
        guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent("paused").path),
              let fd = SimulatorMicrophoneWriter.openPipe(in: directory) else { return .paused }
        Darwin.close(fd)
        return .ready
    }
}

/// One writer per capture, including when resuming the same guest recording.
/// Revocation waits for an outstanding nonblocking write before releasing the session.
final class SimulatorMicrophoneWriter: Sendable {
    enum Result { case sent, dropped, inactive, readerLost }

    private let directory: URL
    private let active = Mutex(true)

    init(directory: URL) {
        self.directory = directory
    }

    @discardableResult
    func close() -> Bool {
        active.withLock {
            let wasActive = $0
            $0 = false
            return wasActive
        }
    }

    fileprivate static func openPipe(in directory: URL) -> Int32? {
        let path = directory.appendingPathComponent("input").path
        let fd = Darwin.open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFIFO,
              fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    func send(_ data: Data) -> Result {
        active.withLock { active in
            guard active else { return .inactive }
            guard let fd = Self.openPipe(in: directory) else {
                active = false
                return .readerLost
            }
            defer { Darwin.close(fd) }
            let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if written < 0 && errno == EPIPE {
                active = false
                return .readerLost
            }
            return written == data.count ? .sent : .dropped
        }
    }
}
