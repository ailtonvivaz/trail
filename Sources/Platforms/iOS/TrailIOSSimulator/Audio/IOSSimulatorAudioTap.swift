import CoreAudio
import Darwin
import Foundation
import TrailRuntime
import TrailScreenRecording

/// The sound of one iOS Simulator, taken with a Core Audio process tap on every audio process that descends from
/// the simulator's `launchd_sim` (the one whose arguments carry the UDID). The tap is private, does not mute the
/// host (`.unmuted`) and mixes down to stereo; an aggregate device with only that tap is what the IOProc reads.
/// Processes come and go while the simulator runs, so a listener on the system's process-object list rebuilds the
/// tap's process list. The IOProc is not called while the
/// simulator is silent: the writer fills the gap with silence from the host stamps.
///
/// Lifecycle: `start` returns at once and does the whole setup on `control`; `stop` runs the teardown on the same
/// queue behind it, so a stop right after a start never leaves a tap behind. Every Core Audio object created is
/// destroyed on the failing path too (`teardown` is the one exit, and tolerates half-built state).
///
/// Threading: `control` (serial) owns every field below and all Core Audio setup/teardown and listener work.
/// The IOProc block runs on `io` (serial, a dispatch queue, not the HAL's realtime thread), copies the buffers
/// into a `Data` and hands them to the sink there, so a slow sink can never stall the HAL.
///
/// Permission: `start` asks `SystemAudioRecordingEnvironment.assertAllowed()` before any tap exists; refused means
/// the setting is off (the video asked for sound anyway), the sink is abandoned as `.soundSettingOff` and nothing
/// is created. A tap macOS refuses (`SystemAudioTapStatus`) reports `.denied` to the intent and abandons as
/// `.permissionDenied`; any other failure abandons as `.captureFailed` with the status in the debug log.
final class IOSSimulatorAudioTap: @unchecked Sendable {
    private let control = DispatchQueue(label: "dev.trail.ios-simulator.audio-tap.control")
    private let io = DispatchQueue(label: "dev.trail.ios-simulator.audio-tap.io", qos: .userInteractive)

    // Confined to `control`.
    private var udid = ""
    private var sink: ScreenAudioWriter?
    private var description: CATapDescription?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var listener: AudioObjectPropertyListenerBlock?
    private var simulatorRoot: pid_t?
    private var followed: Set<AudioObjectID> = []
    private var started = false
    private var stopped = false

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
                try setUp()
            } catch let failure as TapFailure {
                IOSSimulatorLog.runtime.debug(
                    "Simulator sound tap failed at \(failure.step, privacy: .public); status=\(Int(failure.status), privacy: .public)"
                )
                if failure.isPermission { SystemAudioRecordingEnvironment.current?.report(.denied) }
                teardown()
                sink.abandon(reason: failure.isPermission ? .permissionDenied : .captureFailed)
            } catch {
                IOSSimulatorLog.runtime.debug("Simulator sound tap failed; cause=\(error: error)")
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
                stopped = true
                teardown()
                continuation.resume()
            }
        }
    }

    // MARK: - Setup

    private struct TapFailure: Error {
        let step: StaticString
        let status: OSStatus
        /// Creating the tap failed with the status macOS gives when System Audio Recording is refused.
        var isPermission = false
    }

    private func setUp() throws {
        let objects = Self.audioProcessObjects(root: &simulatorRoot, udid: udid)
        followed = Set(objects)

        let description = CATapDescription(stereoMixdownOfProcesses: objects)
        description.name = "Trail device audio \(udid)"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        self.description = description

        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr else {
            // Only macOS's own refusal status counts as a permission failure; the rest is `capture_failed`.
            throw TapFailure(step: "create-tap", status: status, isPermission: SystemAudioTapStatus.isPermissionRefusal(status))
        }
        tapID = tap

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
        deviceID = device

        // Follow simulator processes that start (or stop playing) after the tap exists.
        var listAddress = Self.address(kAudioHardwarePropertyProcessObjectList)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.processListChanged() }
        status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &listAddress, control, block)
        guard status == noErr else { throw TapFailure(step: "add-listener", status: status) }
        listener = block

        guard let sink else { throw TapFailure(step: "no-sink", status: OSStatus(kAudioHardwareBadObjectError)) }
        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, io) { _, inputData, inputTime, _, _ in
            Self.deliver(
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
        procID = proc

        status = AudioDeviceStart(device, proc)
        guard status == noErr else { throw TapFailure(step: "device-start", status: status) }
        IOSSimulatorLog.runtime.debug(
            "Simulator sound tap started processes=\(objects.count, privacy: .public) rate=\(sampleRate, privacy: .public) channels=\(channels, privacy: .public)"
        )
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
        if deviceID != kAudioObjectUnknown, let procID {
            Self.log(AudioDeviceStop(deviceID, procID), "device-stop")
            Self.log(AudioDeviceDestroyIOProcID(deviceID, procID), "destroy-ioproc")
        }
        procID = nil
        // The IOProc is gone: whatever it already queued reaches the sink before the caller finishes the file.
        io.sync {}
        if deviceID != kAudioObjectUnknown {
            Self.log(AudioHardwareDestroyAggregateDevice(deviceID), "destroy-aggregate")
            deviceID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            Self.log(AudioHardwareDestroyProcessTap(tapID), "destroy-tap")
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        description = nil
    }

    private static func log(_ status: OSStatus, _ step: StaticString) {
        guard status != noErr else { return }
        IOSSimulatorLog.runtime.debug(
            "Simulator sound tap teardown step failed step=\(step, privacy: .public) status=\(Int(status), privacy: .public)"
        )
    }

    // MARK: - Following processes (control queue)

    private func processListChanged() {
        guard !stopped, let description, tapID != kAudioObjectUnknown else { return }
        let objects = Self.audioProcessObjects(root: &simulatorRoot, udid: udid)
        guard Set(objects) != followed else { return }
        followed = Set(objects)
        description.processes = objects
        var descriptionAddress = Self.address(kAudioTapPropertyDescription)
        var value: CATapDescription = description
        let status = AudioObjectSetPropertyData(
            tapID, &descriptionAddress, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), &value
        )
        IOSSimulatorLog.runtime.debug(
            "Simulator sound tap followed processes=\(objects.count, privacy: .public) status=\(Int(status), privacy: .public)"
        )
    }

    // MARK: - IOProc (io queue)

    private static func deliver(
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
    /// (the simulator may boot after the recording starts).
    private static func audioProcessObjects(root: inout pid_t?, udid: String) -> [AudioObjectID] {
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
        for pid in allPIDs() {
            var name = [CChar](repeating: 0, count: 64)
            guard proc_name(pid, &name, UInt32(name.count)) > 0, String(cString: name) == "launchd_sim" else { continue }
            if processArguments(of: pid).contains(udid) { return pid }
        }
        return nil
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
