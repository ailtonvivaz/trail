import CoreAudio
import Darwin
import Foundation
import TrailIOSSimulator
import TrailLogging
import TrailRuntime

/// Follows the selected app even when it first opens audio after the selection.
/// Core Audio reports the running state of the stream, independently of its contents.
final class SimulatorMicrophoneActivity: @unchecked Sendable {
    enum Signal: Hashable, Sendable {
        case processes, defaultInput
        case running(AudioObjectID), runningInput(AudioObjectID), inputDevices(AudioObjectID)

        static func activity(_ process: AudioObjectID) -> [Self] {
            [.running(process), .runningInput(process), .inputDevices(process)]
        }
    }

    protocol Source: Sendable {
        func applications(in nativeIdentifier: String) throws -> [AudioObjectID: String]
        func defaultInput() throws -> AudioDeviceID?
        func isRunningInput(_ process: AudioObjectID) throws -> Bool
        func inputDevices(_ process: AudioObjectID) throws -> [AudioDeviceID]
        func scheduleVerification(_ work: DispatchWorkItem, after delay: TimeInterval, on queue: DispatchQueue)
        func listen(
            _ signal: Signal, on queue: DispatchQueue, changed: @escaping @Sendable () -> Void
        ) throws -> () -> Void
    }

    /// The Mac input the app must read for its recording to count.
    enum Input: Sendable, Equatable {
        /// The Mac's default input, the simulator's host route.
        case systemDefault
        /// One device, such as Trail Microphone.
        case device(AudioDeviceID)
    }

    private static let logger = TrailLogger(.ios, "microphone")
    private let nativeIdentifier: String
    private let input: Input
    private let applicationID: String
    private let source: any Source
    private let onChange: @Sendable (Bool) -> Void
    private let queue = DispatchQueue(label: "trail.simulator.microphone.activity")
    private let queueKey = DispatchSpecificKey<Void>()
    /// When to read the input bit again after the last signal of a burst. Core Audio sets it up to
    /// about half a second after the IO notifications and sends no notification of its own, so one
    /// read is not enough; the reads stop at the end of the list.
    static let verificationDelays: [TimeInterval] = [0.3, 0.8, 1.5, 3]

    // All listener changes and deliveries run on queue, including the initial snapshot.
    private var listeners: [Signal: () -> Void] = [:]
    private var processes: Set<AudioObjectID> = []
    private var active: Set<AudioObjectID>?
    private var verification: DispatchWorkItem?

    convenience init(
        nativeIdentifier: String, applicationID: String, input: Input = .systemDefault,
        onChange: @escaping @Sendable (Bool) -> Void
    ) throws {
        try self.init(
            nativeIdentifier: nativeIdentifier, applicationID: applicationID, input: input,
            source: Hardware(), onChange: onChange
        )
    }

    init(
        nativeIdentifier: String, applicationID: String, input: Input = .systemDefault, source: any Source,
        onChange: @escaping @Sendable (Bool) -> Void
    ) throws {
        self.nativeIdentifier = nativeIdentifier
        self.applicationID = applicationID
        self.input = input
        self.source = source
        self.onChange = onChange
        queue.setSpecific(key: queueKey, value: ())
        try queue.sync {
            do {
                try listen(.processes)
                try listen(.defaultInput)
                try refresh(.processes)
            } catch {
                removeListeners()
                Self.logger.debug("Could not observe simulator microphone activity: \(error: error)")
                throw TrailError(code: .capabilityUnavailable, message: "Could not prepare the simulator microphone.")
            }
        }
    }

    deinit { close() }

    func close() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            removeListeners()
        } else {
            queue.sync { removeListeners() }
        }
    }

    private func removeListeners() {
        cancelVerification()
        for cancel in listeners.values { cancel() }
        listeners.removeAll()
    }

    private func listen(_ signal: Signal) throws {
        guard listeners[signal] == nil else { return }
        listeners[signal] = try source.listen(signal, on: queue) { [weak self] in
            guard let self, self.listeners[signal] != nil else { return }
            self.changed(signal)
        }
    }

    private func changed(_ signal: Signal?, verification attempt: Int = 0) {
        do {
            try refresh(signal, verification: attempt)
        } catch {
            // A process can exit between the notification and the property read.
            Self.logger.debug("Could not refresh simulator microphone activity: \(error: error)")
            publish([])
        }
    }

    private func followProcesses() throws -> Bool {
        let apps = try source.applications(in: nativeIdentifier)
        let current = Set(apps.keys.filter { apps[$0] == applicationID })
        let added = current.subtracting(processes)
        if current != processes { cancelVerification() }
        for old in processes.subtracting(current) {
            for signal in Signal.activity(old) { listeners.removeValue(forKey: signal)?() }
        }
        processes.formIntersection(current)
        for process in added {
            let signals = Signal.activity(process)
            do {
                for signal in signals { try listen(signal) }
            } catch {
                for signal in signals { listeners.removeValue(forKey: signal)?() }
                throw error
            }
            processes.insert(process)
        }
        return !added.isEmpty
    }

    /// `signal` is nil for a verification; `attempt` counts the verifications since the last signal.
    private func refresh(_ signal: Signal?, verification attempt: Int = 0) throws {
        let verify = switch signal {
        case .processes: try followProcesses()
        case .some: true
        case nil: attempt < Self.verificationDelays.count
        }
        var running: Set<AudioObjectID> = []
        if !processes.isEmpty, let input = try expectedInput(), input != kAudioObjectUnknown {
            // The running bit covers the entire process, so multiple inputs are ambiguous.
            running = try processes.filter { process in
                try source.isRunningInput(process) && source.inputDevices(process) == [input]
            }
        }
        if !running.isEmpty || processes.isEmpty {
            cancelVerification()
        } else if verify {
            // The IO/device notifications can precede the input bit settling, and the bit itself
            // sends no notification. Read it again a few times after the last signal in the burst.
            cancelVerification()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.verification != nil else { return }
                self.verification = nil
                self.changed(nil, verification: attempt + 1)
            }
            verification = work
            source.scheduleVerification(work, after: Self.verificationDelays[attempt], on: queue)
        }
        publish(running)
    }

    private func expectedInput() throws -> AudioDeviceID? {
        switch input {
        case .systemDefault: try source.defaultInput()
        case let .device(device): device
        }
    }

    private func cancelVerification() {
        verification?.cancel()
        verification = nil
    }

    private func publish(_ running: Set<AudioObjectID>) {
        let previous = active
        active = running
        if let previous, previous.isEmpty == running.isEmpty {
            // A single process-list notification can contain both exit and relaunch.
            guard !running.isEmpty, previous.isDisjoint(with: running) else { return }
            onChange(false)
            guard !listeners.isEmpty else { return }
        }
        onChange(!running.isEmpty)
    }

    /// The simulator, container and app must all belong to the executable path.
    /// Liveness alone cannot establish which simulator owns a PID.
    static func ownsExecutable(_ path: String?, nativeIdentifier: String) -> Bool {
        let marker = "/CoreSimulator/Devices/\(nativeIdentifier)/data/Containers/Bundle/Application/"
        guard let path, let match = path.range(of: marker, options: .backwards) else { return false }
        let suffix = path[match.upperBound...].split(separator: "/")
        return suffix.count == 3 && suffix[1].hasSuffix(".app")
    }
}

private extension SimulatorMicrophoneActivity {
    struct Hardware: Source {
        func applications(in nativeIdentifier: String) throws -> [AudioObjectID: String] {
            var apps: [AudioObjectID: String] = [:]
            for process in try AudioHardwareSystem.shared.processes {
                do {
                    let pid = try process.pid
                    guard ownsExecutable(executable(pid), nativeIdentifier: nativeIdentifier) else { continue }
                    apps[process.id] = IOSSimulatorProcessIdentity.bundleIdentifier(processID: pid)
                } catch {
                    logger.debug("Audio process disappeared during discovery: \(error: error)")
                }
            }
            return apps
        }

        private func executable(_ pid: pid_t) -> String? {
            guard pid > 0 else { return nil }
            var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
            let count = proc_pidpath(pid, &path, UInt32(path.count))
            guard count > 0 else { return nil }
            return String(decoding: path.prefix(Int(count)), as: UTF8.self)
        }

        func defaultInput() throws -> AudioDeviceID? {
            try AudioHardwareSystem.shared.defaultInputDevice?.id
        }

        func scheduleVerification(_ work: DispatchWorkItem, after delay: TimeInterval, on queue: DispatchQueue) {
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }

        func isRunningInput(_ process: AudioObjectID) throws -> Bool {
            try AudioHardwareProcess(id: process).isRunningInput
        }

        private var inputs: AudioObjectPropertyAddress {
            PropertyAddress(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
        }

        func inputDevices(_ process: AudioObjectID) throws -> [AudioDeviceID] {
            let data = try AudioHardwareProcess(id: process).propertyData(address: inputs)
            let stride = MemoryLayout<AudioDeviceID>.stride
            guard data.count.isMultiple(of: stride) else { throw AudioHardwareError(kAudioHardwareBadPropertySizeError) }
            var devices = [AudioDeviceID](repeating: 0, count: data.count / stride)
            _ = devices.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            return devices
        }

        func listen(
            _ signal: Signal, on queue: DispatchQueue, changed: @escaping @Sendable () -> Void
        ) throws -> () -> Void {
            let system = AudioObjectID(kAudioObjectSystemObject)
            let (object, address) = switch signal {
            case .processes: (system, PropertyAddress(kAudioHardwarePropertyProcessObjectList))
            case .defaultInput: (system, PropertyAddress(kAudioHardwarePropertyDefaultInputDevice))
            case .running(let process): (process, PropertyAddress(kAudioProcessPropertyIsRunning))
            case .runningInput(let process): (process, PropertyAddress(kAudioProcessPropertyIsRunningInput))
            case .inputDevices(let process): (process, inputs)
            }
            var property = address
            let block: AudioObjectPropertyListenerBlock = { _, _ in changed() }
            let status = AudioObjectAddPropertyListenerBlock(object, &property, queue, block)
            guard status == noErr else { throw AudioHardwareError(status) }
            return {
                let result = AudioObjectRemovePropertyListenerBlock(object, &property, queue, block)
                if result != noErr {
                    logger.debug("Could not remove microphone activity listener", ["status": .public(Int(result))])
                }
            }
        }
    }
}
