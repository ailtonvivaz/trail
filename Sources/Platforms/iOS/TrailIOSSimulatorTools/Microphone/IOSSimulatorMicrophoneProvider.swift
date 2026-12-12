import Darwin
import Foundation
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

    private struct Input {
        let directory: URL
        let onEvent: @Sendable (MicrophoneProviderEvent) -> Void
        let usesHost: Bool
        var monitor: DispatchSourceFileSystemObject?
        var process: DispatchSourceProcess?
        var capture: HostMicrophoneCapture?
        var started = false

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
                try await MicrophoneAudio.authorizeHost()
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

    // No reader means no guest capture. Drop live samples instead of queuing pre-roll.
    private nonisolated static func send(_ data: Data, to url: URL) {
        let fd = open(url.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFIFO,
              fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else { return }
        data.withUnsafeBytes { bytes in
            _ = Darwin.write(fd, bytes.baseAddress, bytes.count)
        }
    }

    private static var inputError: TrailError {
        TrailError(code: .capabilityUnavailable, message: "Could not prepare the simulator microphone.")
    }

    private func readMarkers(_ id: DeviceID, _ directory: URL) {
        guard var input = inputs[id], input.directory == directory else { return }
        if !input.started {
            guard let data = FileManager.default.contents(atPath: directory.appendingPathComponent("started").path),
                  let pid = Int32(String(decoding: data, as: UTF8.self)), pid > 0 else { return }
            input.started = true
            let process = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
            process.setEventHandler { [weak self] in
                Task { await self?.processExited(id, directory) }
            }
            input.process = process
            inputs[id] = input
            input.onEvent(.started)
            process.resume()
        }
        if let data = FileManager.default.contents(atPath: directory.appendingPathComponent("finished").path),
           let duration = Double(String(decoding: data, as: UTF8.self)), duration.isFinite, duration >= 0 {
            finish(id, directory, event: .finished(duration: duration))
            return
        }
        if input.usesHost {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("paused").path) {
                input.capture?.stop()
                inputs[id]?.capture = nil
                input.onEvent(.level(0))
                return
            }
            if input.capture == nil {
                let url = directory.appendingPathComponent("input")
                do {
                    inputs[id]?.capture = try MicrophoneAudio.startHost(
                        onFailure: { [weak self] in
                            Task { await self?.finish(id, directory, event: .failed) }
                        },
                        onPCM: { Self.send($0, to: url) }
                    )
                } catch {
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

    private func processExited(_ id: DeviceID, _ directory: URL) {
        readMarkers(id, directory)
        finish(id, directory, event: .failed)
    }

    private func finish(_ id: DeviceID, _ directory: URL, event: MicrophoneProviderEvent) {
        guard let input = inputs[id], input.directory == directory else { return }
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
