import CoreAudio
import Darwin
import Foundation
import Synchronization
import TrailRuntime
import TrailScreenRecording

/// The sound of one iOS Simulator, taken with a Core Audio process tap on every audio process that descends from
/// the simulator's `launchd_sim` (the one whose arguments carry the UDID). The tap is private, does not mute the
/// host (`.unmuted`) and mixes down to stereo; an aggregate device with only that tap is what the IOProc reads.
/// The IOProc is not called while the simulator is silent: the writer fills the gap with silence from the host
/// stamps.
///
/// Following processes: a process that starts playing after the tap exists (VoiceOver's `vot`, the app) is not in
/// it. A listener on the system's process-object list first asks the running tap to take the new list
/// (`kAudioTapPropertyDescription`). Core Audio can refuse that for a tap in use (seen: `'!hog'`, every time, so
/// the recording stayed silent); the tap and its aggregate are then rebuilt with the new list, the new chain
/// built before the old one stops so the gap is only the switch itself, which the writer fills with silence. A
/// rebuild that fails is logged at error level and ends the track (`markInterrupted`): a track that cannot follow
/// the device is not passed off as its sound.
///
/// Lifecycle: `start` returns at once and does the whole setup on `control`; `stop` runs the teardown on the same
/// queue behind it, so a stop right after a start never leaves a tap behind. Every Core Audio object created is
/// destroyed on the failing path too (`teardown` is the one exit, and tolerates half-built state).
///
/// Threading: `control` (serial) owns every field below and all Core Audio setup/teardown and listener work.
/// The IOProc block runs on `io` (serial, a dispatch queue, not the HAL's realtime thread), copies the buffers
/// into a `Data` and hands them to the sink there, so a slow sink can never stall the HAL. Old and new chains
/// share `io`, so blocks reach the sink in order across a rebuild.
///
/// Permission: `start` asks `SystemAudioRecordingEnvironment.assertAllowed()` before any tap exists; refused means
/// the setting is off (the video asked for sound anyway), the sink is abandoned as `.soundSettingOff` and nothing
/// is created. A tap macOS refuses (`SystemAudioTapStatus`) reports `.denied` to the intent and abandons as
/// `.permissionDenied`; any other failure abandons as `.captureFailed` with the status in the error log. Usually
/// macOS does not refuse: without the permission the tap runs and delivers zeros. So `stop` reads the permission
/// (`SystemAudioTapEvidence`), and a track of zeros without it is abandoned as `.permissionDenied` too.
final class IOSSimulatorAudioTap: @unchecked Sendable {
    private let control = DispatchQueue(label: "dev.trail.ios-simulator.audio-tap.control")
    private let io = DispatchQueue(label: "dev.trail.ios-simulator.audio-tap.io", qos: .userInteractive)

    /// One tap, the private aggregate that reads it and the IOProc on that aggregate. Fields stay unknown/nil
    /// for the steps not reached, so `destroy` tolerates a half-built chain.
    private struct Chain {
        var description: CATapDescription?
        var tapID = AudioObjectID(kAudioObjectUnknown)
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var procID: AudioDeviceIOProcID?
    }

    // Confined to `control`.
    private var udid = ""
    private var sink: ScreenAudioWriter?
    private var chain = Chain()
    private var listener: AudioObjectPropertyListenerBlock?
    private var simulatorRoot: pid_t?
    private var followed: Set<AudioObjectID> = []
    private var started = false
    private var stopped = false
    /// The running chain was set up and its device started: what it heard says something about the permission.
    private var listened = false

    /// Set on `io`, read on `control` after the IOProc stopped.
    private let heardSound = Atomic<Bool>(false)

    init() {}

    /// Begins taking the simulator's sound into `sink`. Never throws: every failure ends in `sink.abandon`.
    func start(udid: String, sink: ScreenAudioWriter) {
        control.async { [self] in
            guard !started, !stopped else { return }
            started = true
            self.udid = udid
            self.sink = sink
            do {
                try SystemAudioRecordingEnvironment.assertAllowed()
            } catch {
                IOSSimulatorLog.runtime.debug("Simulator sound not recorded: the system audio gate is closed; cause=\(error: error)")
                sink.abandon(reason: .soundSettingOff)
                return
            }
            do {
                try setUp(sink: sink)
            } catch let failure as TapFailure {
                IOSSimulatorLog.runtime.error(
                    "Simulator sound tap failed at \(failure.step, privacy: .public); status=\(Int(failure.status), privacy: .public)"
                )
                if failure.isPermission { SystemAudioRecordingEnvironment.current?.report(.denied) }
                teardown()
                sink.abandon(reason: failure.isPermission ? .permissionDenied : .captureFailed)
            } catch {
                IOSSimulatorLog.runtime.error("Simulator sound tap failed; cause=\(error: error)")
                teardown()
                sink.abandon(reason: .captureFailed)
            }
        }
    }

    /// Stops the IOProc, drains what it already queued into the sink and destroys the aggregate device and the
    /// tap. Idempotent. Call it before the sink's `finish`, so the last blocks are in.
    func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            control.async { [self] in
                let firstStop = !stopped
                stopped = true
                teardown()
                if firstStop { settlePermission() }
                continuation.resume()
            }
        }
    }

    /// After the last block: reports what the recording proved about the permission, and drops a track that is
    /// macOS's zeros instead of the simulator's silence.
    private func settlePermission() {
        guard listened, let sink else { return }
        let heard = heardSound.load(ordering: .acquiring)
        let onRecord = SystemAudioPermissionReader.read()
        if let proved = SystemAudioTapEvidence.permission(heardSound: heard, onRecord: onRecord) {
            SystemAudioRecordingEnvironment.current?.report(proved)
        }
        guard SystemAudioTapEvidence.isRefusal(heardSound: heard, onRecord: onRecord) else { return }
        IOSSimulatorLog.runtime.error("Simulator sound is only zeros: macOS has not granted System Audio Recording")
        sink.abandon(reason: .permissionDenied)
    }

    // MARK: - Setup

    private struct TapFailure: Error {
        let step: StaticString
        let status: OSStatus
        /// Creating the tap failed with the status macOS gives when System Audio Recording is refused.
        var isPermission = false
    }

    private func setUp(sink: ScreenAudioWriter) throws {
        let objects = Self.audioProcessObjects(root: &simulatorRoot, udid: udid)
        followed = Set(objects)

        // Follow simulator processes that start (or stop playing) after the tap exists.
        var listAddress = Self.address(kAudioHardwarePropertyProcessObjectList)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.processListChanged() }
        let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &listAddress, control, block)
        guard status == noErr else { throw TapFailure(step: "add-listener", status: status) }
        listener = block

        chain = try makeChain(processes: objects, sink: sink)
        let startStatus = AudioDeviceStart(chain.deviceID, chain.procID)
        guard startStatus == noErr else { throw TapFailure(step: "device-start", status: startStatus) }
        listened = true
        IOSSimulatorLog.runtime.debug("Simulator sound tap started processes=\(objects.count, privacy: .public)")
    }

    /// Creates a tap on `processes`, a private aggregate with only that tap and an IOProc feeding `sink`; the
    /// device is not started. On failure whatever it created is destroyed before it throws.
    private func makeChain(processes: [AudioObjectID], sink: ScreenAudioWriter) throws -> Chain {
        var chain = Chain()
        do {
            let description = CATapDescription(stereoMixdownOfProcesses: processes)
            description.name = "Trail device audio \(udid)"
            description.isPrivate = true
            description.muteBehavior = .unmuted
            chain.description = description

            var tap = AudioObjectID(kAudioObjectUnknown)
            var status = AudioHardwareCreateProcessTap(description, &tap)
            guard status == noErr else {
                // Only macOS's own refusal status counts as a permission failure; the rest is `capture_failed`.
                throw TapFailure(step: "create-tap", status: status, isPermission: SystemAudioTapStatus.isPermissionRefusal(status))
            }
            chain.tapID = tap

            var formatAddress = Self.address(kAudioTapPropertyFormat)
            var asbd = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout.size(ofValue: asbd))
            status = AudioObjectGetPropertyData(tap, &formatAddress, 0, nil, &size, &asbd)
            guard status == noErr else { throw TapFailure(step: "tap-format", status: status) }
            guard let format = Self.sampleFormat(of: asbd) else {
                throw TapFailure(step: "tap-format-unsupported", status: OSStatus(kAudioHardwareUnsupportedOperationError))
            }
            let sampleRate = Int(asbd.mSampleRate.rounded())
            let channels = Int(asbd.mChannelsPerFrame)
            guard sampleRate > 0, channels > 0 else {
                throw TapFailure(step: "tap-format-empty", status: OSStatus(kAudioHardwareUnsupportedOperationError))
            }
            let isInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0

            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Trail device audio",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [
                    [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true],
                ],
            ]
            var device = AudioObjectID(kAudioObjectUnknown)
            status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device)
            guard status == noErr else { throw TapFailure(step: "create-aggregate", status: status) }
            chain.deviceID = device

            var proc: AudioDeviceIOProcID?
            status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, io) { [self] _, inputData, inputTime, _, _ in
                deliver(
                    inputData,
                    time: inputTime.pointee,
                    format: format,
                    sampleRate: sampleRate,
                    channels: channels,
                    isInterleaved: isInterleaved,
                    sink: sink
                )
            }
            guard status == noErr, let proc else { throw TapFailure(step: "create-ioproc", status: status) }
            chain.procID = proc
            return chain
        } catch {
            Self.destroy(chain)
            throw error
        }
    }

    /// Destroys the stopped chain's IOProc, aggregate and tap, in that order.
    private static func destroy(_ chain: Chain) {
        if chain.deviceID != kAudioObjectUnknown, let procID = chain.procID {
            log(AudioDeviceDestroyIOProcID(chain.deviceID, procID), "destroy-ioproc")
        }
        if chain.deviceID != kAudioObjectUnknown {
            log(AudioHardwareDestroyAggregateDevice(chain.deviceID), "destroy-aggregate")
        }
        if chain.tapID != kAudioObjectUnknown {
            log(AudioHardwareDestroyProcessTap(chain.tapID), "destroy-tap")
        }
    }

    // MARK: - Teardown (control queue)

    private func teardown() {
        if let listener {
            var listAddress = Self.address(kAudioHardwarePropertyProcessObjectList)
            Self.log(
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &listAddress, control, listener),
                "remove-listener"
            )
            self.listener = nil
        }
        if chain.deviceID != kAudioObjectUnknown, let procID = chain.procID {
            Self.log(AudioDeviceStop(chain.deviceID, procID), "device-stop")
        }
        // The IOProc is stopped: whatever it already queued reaches the sink before the caller finishes the file.
        io.sync {}
        Self.destroy(chain)
        chain = Chain()
    }

    private static func log(_ status: OSStatus, _ step: StaticString) {
        guard status != noErr else { return }
        IOSSimulatorLog.runtime.debug(
            "Simulator sound tap teardown step failed step=\(step, privacy: .public) status=\(Int(status), privacy: .public)"
        )
    }

    // MARK: - Following processes (control queue)

    private func processListChanged() {
        guard !stopped, let sink, let description = chain.description, chain.tapID != kAudioObjectUnknown else { return }
        let objects = Self.audioProcessObjects(root: &simulatorRoot, udid: udid)
        guard Set(objects) != followed else { return }

        // A fresh description with the same identity: the running aggregate keeps reading the same tap.
        let updated = CATapDescription(stereoMixdownOfProcesses: objects)
        updated.uuid = description.uuid
        updated.name = description.name
        updated.isPrivate = true
        updated.muteBehavior = .unmuted
        var descriptionAddress = Self.address(kAudioTapPropertyDescription)
        var value = Unmanaged.passUnretained(updated)
        let status = withExtendedLifetime(updated) {
            AudioObjectSetPropertyData(
                chain.tapID, &descriptionAddress, 0, nil, UInt32(MemoryLayout.size(ofValue: value)), &value
            )
        }
        if status == noErr {
            chain.description = updated
            followed = Set(objects)
            IOSSimulatorLog.runtime.debug("Simulator sound tap followed processes=\(objects.count, privacy: .public)")
            return
        }
        IOSSimulatorLog.runtime.debug(
            "Simulator sound tap refused the new process list; rebuilding it processes=\(objects.count, privacy: .public) status=\(Int(status), privacy: .public)"
        )
        rebuild(processes: objects, sink: sink)
    }

    /// Replaces the running chain with one on `processes`: the new chain is built first, then the old device
    /// stops and the new one starts, so the gap is only the switch.
    private func rebuild(processes: [AudioObjectID], sink: ScreenAudioWriter) {
        let next: Chain
        do {
            next = try makeChain(processes: processes, sink: sink)
        } catch let failure as TapFailure {
            endTrack(step: failure.step, status: failure.status, sink: sink)
            return
        } catch {
            IOSSimulatorLog.runtime.error("Simulator sound tap could not follow the device's processes; cause=\(error: error)")
            endTrack(step: "rebuild", status: OSStatus(kAudioHardwareUnspecifiedError), sink: sink)
            return
        }
        let previous = chain
        if previous.deviceID != kAudioObjectUnknown, let procID = previous.procID {
            Self.log(AudioDeviceStop(previous.deviceID, procID), "device-stop")
        }
        let status = AudioDeviceStart(next.deviceID, next.procID)
        guard status == noErr else {
            Self.destroy(next)
            // The old chain is stopped too: nothing is listening any more.
            io.sync {}
            Self.destroy(previous)
            chain = Chain()
            endTrack(step: "device-start", status: status, sink: sink)
            return
        }
        chain = next
        followed = Set(processes)
        Self.destroy(previous)
        IOSSimulatorLog.runtime.debug("Simulator sound tap rebuilt processes=\(processes.count, privacy: .public)")
    }

    /// The track can no longer follow the device: logs why and ends it, keeping what was recorded.
    private func endTrack(step: StaticString, status: OSStatus, sink: ScreenAudioWriter) {
        IOSSimulatorLog.runtime.error(
            "Simulator sound tap could not follow the device's processes; the sound track ends here step=\(step, privacy: .public) status=\(Int(status), privacy: .public)"
        )
        teardown()
        sink.markInterrupted()
    }

    // MARK: - IOProc (io queue)

    private func deliver(
        _ inputData: UnsafePointer<AudioBufferList>,
        time: AudioTimeStamp,
        format: ScreenAudioPCMBlock.SampleFormat,
        sampleRate: Int,
        channels: Int,
        isInterleaved: Bool,
        sink: ScreenAudioWriter
    ) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        let bytesPerSample = format.bytesPerSample
        var samples = Data()
        if isInterleaved {
            guard let buffer = buffers.first, let data = buffer.mData, buffer.mDataByteSize > 0 else { return }
            samples = Data(bytes: data, count: Int(buffer.mDataByteSize))
        } else {
            // One buffer per channel: interleave into frames.
            guard buffers.count == channels, let first = buffers.first, first.mDataByteSize > 0 else { return }
            let frames = Int(first.mDataByteSize) / bytesPerSample
            samples = Data(count: frames * channels * bytesPerSample)
            samples.withUnsafeMutableBytes { out in
                for (channel, buffer) in buffers.enumerated() {
                    guard let source = buffer.mData, Int(buffer.mDataByteSize) / bytesPerSample >= frames else { continue }
                    for frame in 0..<frames {
                        memcpy(
                            out.baseAddress! + (frame * channels + channel) * bytesPerSample,
                            source + frame * bytesPerSample,
                            bytesPerSample
                        )
                    }
                }
            }
        }
        if !heardSound.load(ordering: .relaxed), SystemAudioTapEvidence.hasSound(samples, format: format) {
            heardSound.store(true, ordering: .releasing)
        }
        sink.appendPCM(ScreenAudioPCMBlock(
            samples: samples,
            format: format,
            sampleRate: sampleRate,
            channels: channels,
            hostNanoseconds: ScreenAudioHostTime.nanoseconds(machTicks: time.mHostTime)
        ))
    }

    private static func sampleFormat(of asbd: AudioStreamBasicDescription) -> ScreenAudioPCMBlock.SampleFormat? {
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return nil }
        if asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32 { return .float32 }
        if asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0, asbd.mBitsPerChannel == 16 { return .int16 }
        return nil
    }

    // MARK: - Process discovery

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    /// The Core Audio process objects of the simulator's process tree. `root` is looked up again while unknown
    /// (the simulator may boot after the recording starts) and when it is no longer that simulator's
    /// `launchd_sim` (the simulator restarted).
    private static func audioProcessObjects(root: inout pid_t?, udid: String) -> [AudioObjectID] {
        if let current = root, !isLaunchdSim(current, udid: udid) { root = nil }
        if root == nil { root = launchdSimPID(udid: udid) }
        guard let root else { return [] }
        let tree = descendants(of: root)

        let system = AudioObjectID(kAudioObjectSystemObject)
        var listAddress = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &listAddress, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &listAddress, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter { id in
            var pidAddress = address(kAudioProcessPropertyPID)
            var pid: pid_t = -1
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            return AudioObjectGetPropertyData(id, &pidAddress, 0, nil, &pidSize, &pid) == noErr && tree.contains(pid)
        }
    }

    private static func allPIDs() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return [] }
        return Array(pids[0..<Int(filled)]).filter { $0 > 0 }
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let written = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        guard written == Int32(MemoryLayout<proc_bsdinfo>.size) else { return nil }
        return pid_t(info.pbi_ppid)
    }

    private static func descendants(of root: pid_t) -> Set<pid_t> {
        var children: [pid_t: [pid_t]] = [:]
        for pid in allPIDs() {
            if let parent = parentPID(of: pid) { children[parent, default: []].append(pid) }
        }
        var result: Set<pid_t> = []
        var stack = [root]
        while let pid = stack.popLast() {
            if result.insert(pid).inserted { stack += children[pid] ?? [] }
        }
        return result
    }

    /// The `launchd_sim` whose arguments carry the UDID.
    private static func launchdSimPID(udid: String) -> pid_t? {
        allPIDs().first { isLaunchdSim($0, udid: udid) }
    }

    private static func isLaunchdSim(_ pid: pid_t, udid: String) -> Bool {
        var name = [CChar](repeating: 0, count: 64)
        guard proc_name(pid, &name, UInt32(name.count)) > 0, String(cString: name) == "launchd_sim" else { return false }
        return processArguments(of: pid).contains(udid)
    }

    /// KERN_PROCARGS2 flattened to one string (the UDID is searched for, not parsed).
    private static func processArguments(of pid: pid_t) -> String {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return "" }
        return String(decoding: buffer[0..<size].map { $0 == 0 ? UInt8(ascii: " ") : $0 }, as: UTF8.self)
    }
}
