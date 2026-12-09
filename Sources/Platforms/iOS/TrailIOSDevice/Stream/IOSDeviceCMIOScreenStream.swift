#if os(macOS)
import AVFoundation
import CoreMedia
import CoreMediaIO
import Foundation
import Synchronization
import TrailLogging
import TrailMedia
import TrailRuntime

/// Screen stream of a physical iOS device up to `PhysicalDeviceMirroring.lastCoreMediaIOMajorVersion` over USB using CoreMediaIO's low-level C API
/// (`CMIOStreamCopyBufferQueue` + `CMIODeviceStartStream`), passing through the device's own
/// hardware-encoded H.264 (`avc1` + `avcC`, 4-byte length-prefixed AVCC) with zero host re-encoding.
///
/// Why CoreMediaIO: iOS 26 refuses `com.apple.coredevice.displayservice` with `CoreDeviceError 9021`,
/// and the raw QuickTime USB interface (`Valeria@2`) is locked behind Apple's private entitlement
/// `com.apple.coremedia.valeria.allow`. CoreMediaIO is therefore the only sanctioned path on macOS.
///
/// Pre-flight Camera TCC: inside a `.app` bundle, macOS enforces Camera TCC for CoreMediaIO streams.
/// Checking `AVCaptureDevice.authorizationStatus(for: .video)` before starting avoids surprising the
/// user with an unannounced system popup; Trail Desktop presents an explanatory card first and asks
/// macOS for Camera access only when the user clicks Allow.
final class IOSDeviceCMIOScreenStream: IOSDeviceStream, @unchecked Sendable {
    private static let logger = TrailLogger(.ios, "device-cmio-stream")

    /// Set once per process, and only when an iOS 26 USB mirror is actually requested (the property
    /// exposes every USB-connected iOS device to CoreMediaIO).
    private static let screenCapturePropertyEnabled = Mutex(false)

    /// How long we wait for CoreMediaIO to publish the USB device after enabling the property.
    private static let discoveryTimeout: Duration = .seconds(5)

    private struct ConfigKey: Equatable {
        let codec: ScreenStreamCodec
        let data: Data
        let width: Int
        let height: Int
    }

    private struct StreamState {
        var closed = false
        var endedEmitted = false
        var hasReceivedFrame = false
        var firstFrameWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        var lastConfig: ConfigKey?
        var lastSyncUnit: (payload: Data, rtpTimestamp: UInt32)?
        var pendingKeyframeReplay = false
    }

    private let udid: String
    private let cmioDeviceID: CMIODeviceID
    private let cmioStreamID: CMIOStreamID
    private let bufferQueue: CMSimpleQueue
    private let drainQueue: DispatchQueue
    private let events: @Sendable (IOSDeviceStreamEvent) -> Void
    private let onUSBModeTransition: @Sendable (_ window: Duration) -> Void
    private let state = Mutex(StreamState())
    private var aliveListenerBlock: CMIOObjectPropertyListenerBlock?
    private let callbackTarget: IOSDeviceCMIOCallbackTarget
    /// Retained for the whole life of the stream, released only in `deinit`: CoreMediaIO has no way to
    /// unregister the queue-altered callback, so the target must outlive any callback still in flight.
    private let callbackRefcon: UnsafeMutableRawPointer

    static func open(
        udid: String,
        deviceName: String,
        onUSBModeTransition: @escaping @Sendable (_ window: Duration) -> Void = { _ in },
        events: @escaping @Sendable (IOSDeviceStreamEvent) -> Void
    ) async throws -> IOSDeviceCMIOScreenStream {
        try checkCameraAuthorization()
        enableScreenCaptureDevicesIfNeeded()
        let deviceID = try await discoverDeviceID(udid: udid, deviceName: deviceName, timeout: discoveryTimeout)
        return try IOSDeviceCMIOScreenStream(
            udid: udid,
            cmioDeviceID: deviceID,
            onUSBModeTransition: onUSBModeTransition,
            events: events
        )
    }

    /// Checks Camera TCC when running inside an app bundle so Desktop can explain why CoreMediaIO USB
    /// mirroring needs Camera access before macOS shows the system prompt.
    private static func checkCameraAuthorization() throws {
        guard Bundle.main.executableURL?.pathComponents.contains(where: { $0.hasSuffix(".app") }) == true
        else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return
        case .notDetermined:
            throw IOSDeviceMediaFailure.cameraPermissionRequired(
                "Camera access is needed to mirror a device with iOS \(PhysicalDeviceMirroring.lastCoreMediaIOMajorVersion) or earlier via USB."
            )
        case .denied, .restricted:
            throw IOSDeviceMediaFailure.cameraPermissionDenied(
                "Camera access is denied. Allow Camera access for Trail in System Settings."
            )
        @unknown default:
            throw IOSDeviceMediaFailure.cameraPermissionRequired(
                "Camera access is needed to mirror a device with iOS \(PhysicalDeviceMirroring.lastCoreMediaIOMajorVersion) or earlier via USB."
            )
        }
    }

    private init(
        udid: String,
        cmioDeviceID: CMIODeviceID,
        onUSBModeTransition: @escaping @Sendable (_ window: Duration) -> Void,
        events: @escaping @Sendable (IOSDeviceStreamEvent) -> Void
    ) throws {
        self.udid = udid
        self.cmioDeviceID = cmioDeviceID
        self.onUSBModeTransition = onUSBModeTransition
        self.events = events
        self.drainQueue = DispatchQueue(label: "trail.ios.cmio.drain.\(udid)", qos: .userInteractive)

        let streamID = try Self.firstInputStreamID(of: cmioDeviceID)
        self.cmioStreamID = streamID

        // Allocate the CMSimpleQueue via CoreMediaIO; the altered callback dispatches draining onto
        // our serial queue without ever blocking CoreMediaIO's producer thread.
        var queueRef: Unmanaged<CMSimpleQueue>?
        let target = IOSDeviceCMIOCallbackTarget()
        let refcon = Unmanaged.passRetained(target).toOpaque()
        let callback: CMIODeviceStreamQueueAlteredProc = { _, _, rawRefcon in
            guard let rawRefcon else { return }
            let target = Unmanaged<IOSDeviceCMIOCallbackTarget>.fromOpaque(rawRefcon).takeUnretainedValue()
            target.signal()
        }
        let queueStatus = CMIOStreamCopyBufferQueue(streamID, callback, refcon, &queueRef)
        guard queueStatus == noErr, let queue = queueRef?.takeRetainedValue() else {
            Unmanaged<IOSDeviceCMIOCallbackTarget>.fromOpaque(refcon).release()
            Self.logger.debug(
                "CMIOStreamCopyBufferQueue failed",
                ["device": .id(udid), "status": .public(queueStatus)]
            )
            throw IOSDeviceMediaFailure.unavailable("The USB screen capture stream could not be opened.")
        }
        self.bufferQueue = queue
        self.callbackTarget = target
        self.callbackRefcon = refcon

        // The handler runs on the drain queue, never on CoreMediaIO's thread.
        target.arm(queue: drainQueue) { [weak self] in
            self?.drainBuffers()
        }

        // Observe device disconnect so cable unplug ends the stream without waiting for a timeout.
        var aliveAddress = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsAlive),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        let listenerBlock: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            if !Self.deviceIsAlive(self.cmioDeviceID) {
                self.emitEndedOnce("USB screen capture device disconnected")
            }
        }
        let listenerStatus = CMIOObjectAddPropertyListenerBlock(
            cmioDeviceID, &aliveAddress, drainQueue, listenerBlock
        )
        if listenerStatus == noErr {
            self.aliveListenerBlock = listenerBlock
        } else {
            Self.logger.debug(
                "CMIO alive listener could not be attached",
                ["device": .id(udid), "status": .public(listenerStatus)]
            )
        }

        Self.logger.debug(
            "CMIO raw H.264 stream starting",
            ["device": .id(udid), "cmioDevice": .public(cmioDeviceID), "cmioStream": .public(streamID)]
        )
        // Starting CMIO on a cold iOS 26 USB device switches its USB configuration (Config 4 -> 5),
        // briefly re-enumerating USB ~0.3–1.1 s later.
        onUSBModeTransition(.seconds(5))
        let startStatus = CMIODeviceStartStream(cmioDeviceID, streamID)
        guard startStatus == noErr else {
            // `deinit` runs for this failed init: it releases the refcon.
            removeAliveListener()
            target.disarm()
            Self.logger.debug(
                "CMIODeviceStartStream failed",
                ["device": .id(udid), "status": .public(startStatus)]
            )
            throw IOSDeviceMediaFailure.unavailable("The USB screen capture stream did not start.")
        }
    }

    deinit {
        removeAliveListener()
        callbackTarget.disarm()
        Unmanaged<IOSDeviceCMIOCallbackTarget>.fromOpaque(callbackRefcon).release()
    }

    func requestKeyframe() {
        let cached: (config: ConfigKey, sync: (payload: Data, rtpTimestamp: UInt32))? = state.withLock { state in
            guard !state.closed else { return nil }
            if let config = state.lastConfig, let sync = state.lastSyncUnit {
                return (config, sync)
            }
            state.pendingKeyframeReplay = true
            return nil
        }
        guard let cached else { return }
        // Late subscriber (e.g. video recording attaching to an active mirror): replay the latest
        // decoder configuration + IDR access unit immediately without waiting for the next GOP.
        drainQueue.async { [weak self] in
            guard let self, !self.state.withLock({ $0.closed }) else { return }
            self.events(.codecConfiguration(
                codec: cached.config.codec,
                data: cached.config.data,
                visiblePixels: IOSDevicePixelSize(width: cached.config.width, height: cached.config.height)
            ))
            self.events(.accessUnit(
                cached.sync.payload,
                isSync: true,
                rtpTimestamp: cached.sync.rtpTimestamp
            ))
        }
    }

    /// Waits briefly for the first video frame so a cold USB Config 4 -> 5 reconfiguration drop
    /// surfaces before `stream.opened` is sent to any client. Returns `false` when the Session's
    /// generation dropped during startup (caller closes and retries on the new generation); returns
    /// `true` once a frame arrives or `timeout` elapses with the generation still alive.
    func waitUntilReady(
        generationAlive: @escaping @Sendable () -> Bool,
        timeout: Duration = .seconds(2)
    ) async -> Bool {
        if !generationAlive() { return false }
        if state.withLock({ $0.hasReceivedFrame }) { return true }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { [self] in
                await self.waitForFirstFrame()
                return !self.state.withLock({ $0.closed }) && generationAlive()
            }
            group.addTask {
                let clock = ContinuousClock()
                let deadline = clock.now.advanced(by: timeout)
                while !Task.isCancelled {
                    if !generationAlive() { return false }
                    if clock.now >= deadline { return true }
                    do {
                        try await Task.sleep(for: .milliseconds(25))
                    } catch {
                        return generationAlive()
                    }
                }
                return generationAlive()
            }
            let result = await group.next() ?? generationAlive()
            group.cancelAll()
            return result
        }
    }

    private func waitForFirstFrame() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let immediate = state.withLock { state -> Bool in
                    if state.hasReceivedFrame || state.closed || Task.isCancelled { return true }
                    state.firstFrameWaiters[id] = continuation
                    return false
                }
                if immediate { continuation.resume() }
            }
        } onCancel: { [weak self] in
            let waiter = self?.state.withLock { $0.firstFrameWaiters.removeValue(forKey: id) }
            waiter?.resume()
        }
    }

    func close() async throws {
        let (alreadyClosed, waiters) = state.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
            if state.closed { return (true, []) }
            state.closed = true
            let pending = Array(state.firstFrameWaiters.values)
            state.firstFrameWaiters.removeAll()
            return (false, pending)
        }
        for waiter in waiters { waiter.resume() }
        guard !alreadyClosed else { return }

        removeAliveListener()
        callbackTarget.disarm()

        // Stopping CMIO causes macOS to revert USB Config 5 -> 4 ~15.5 s later, briefly re-enumerating USB.
        onUSBModeTransition(.seconds(20))
        let stopStatus = CMIODeviceStopStream(cmioDeviceID, cmioStreamID)
        if stopStatus != noErr {
            Self.logger.debug(
                "CMIODeviceStopStream returned non-zero status",
                ["device": .id(udid), "status": .public(stopStatus)]
            )
        }

        // Drain any remaining queued buffers after stop so no event fires after close() returns.
        await withCheckedContinuation { continuation in
            drainQueue.async { [self] in
                while let raw = CMSimpleQueueDequeue(self.bufferQueue) {
                    _ = Unmanaged<CMSampleBuffer>.fromOpaque(raw).takeRetainedValue()
                }
                continuation.resume()
            }
        }
        Self.logger.debug("CMIO raw H.264 stream closed", ["device": .id(udid)])
    }

    // MARK: - Buffer Drain (Zero-copy H.264 / HEVC pass-through)

    private func drainBuffers() {
        while let raw = CMSimpleQueueDequeue(bufferQueue) {
            let sampleBuffer = Unmanaged<CMSampleBuffer>.fromOpaque(raw).takeRetainedValue()
            guard !state.withLock({ $0.closed }) else { continue }
            processSampleBuffer(sampleBuffer)
        }
    }

    private func processSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              CMFormatDescriptionGetMediaType(formatDescription) == kCMMediaType_Video
        else { return }

        let subType = CMFormatDescriptionGetMediaSubType(formatDescription)
        let codec: ScreenStreamCodec
        let atomKey: String
        switch subType {
        case kCMVideoCodecType_H264:
            codec = .h264
            atomKey = "avcC"
        case kCMVideoCodecType_HEVC:
            codec = .hevc
            atomKey = "hvcC"
        default:
            return
        }

        let dimensions = CMVideoFormatDescriptionGetDimensions(formatDescription)
        let width = Int(dimensions.width)
        let height = Int(dimensions.height)
        guard width > 0, height > 0 else { return }

        if let configData = Self.configurationAtom(from: formatDescription, key: atomKey) {
            let key = ConfigKey(codec: codec, data: configData, width: width, height: height)
            let changed = state.withLock { state -> Bool in
                guard !state.closed, state.lastConfig != key else { return false }
                state.lastConfig = key
                state.lastSyncUnit = nil
                return true
            }
            if changed {
                events(.codecConfiguration(
                    codec: codec,
                    data: configData,
                    visiblePixels: IOSDevicePixelSize(width: width, height: height)
                ))
            }
        }

        guard let payload = Self.copyBlockBufferData(sampleBuffer), !payload.isEmpty else { return }
        let isSync = Self.isSyncSample(sampleBuffer)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let seconds = pts.isValid && pts.seconds.isFinite && pts.seconds >= 0 ? pts.seconds : 0
        let rtpTimestamp = UInt32(truncatingIfNeeded: Int64((seconds * 90_000).rounded()))

        let frameWaiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            if isSync {
                state.lastSyncUnit = (payload, rtpTimestamp)
                state.pendingKeyframeReplay = false
            }
            guard !state.hasReceivedFrame else { return [] }
            state.hasReceivedFrame = true
            let pending = Array(state.firstFrameWaiters.values)
            state.firstFrameWaiters.removeAll()
            return pending
        }
        for waiter in frameWaiters { waiter.resume() }
        guard !state.withLock({ $0.closed }) else { return }
        events(.accessUnit(payload, isSync: isSync, rtpTimestamp: rtpTimestamp))
    }

    private static func configurationAtom(from formatDescription: CMFormatDescription, key: String) -> Data? {
        guard let atoms = CMFormatDescriptionGetExtension(
            formatDescription,
            extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        ) as? [String: Any],
            let data = atoms[key] as? Data,
            !data.isEmpty
        else { return nil }
        return data
    }

    private static func isSyncSample(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first
        else { return true }
        return !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
    }

    private static func copyBlockBufferData(_ sampleBuffer: CMSampleBuffer) -> Data? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        guard length > 0 else { return nil }
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { rawBuffer -> OSStatus in
            guard let base = rawBuffer.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: base)
        }
        guard status == kCMBlockBufferNoErr else { return nil }
        return data
    }

    private func emitEndedOnce(_ detail: String) {
        let shouldEmit = state.withLock { state -> Bool in
            guard !state.closed, !state.endedEmitted else { return false }
            state.endedEmitted = true
            return true
        }
        guard shouldEmit else { return }
        events(.ended(detail))
    }

    private func removeAliveListener() {
        guard let listener = aliveListenerBlock else { return }
        aliveListenerBlock = nil
        var aliveAddress = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsAlive),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        CMIOObjectRemovePropertyListenerBlock(cmioDeviceID, &aliveAddress, drainQueue, listener)
    }

    // MARK: - CoreMediaIO Discovery

    private static func enableScreenCaptureDevicesIfNeeded() {
        let shouldEnable = screenCapturePropertyEnabled.withLock { enabled -> Bool in
            guard !enabled else { return false }
            enabled = true
            return true
        }
        guard shouldEnable else { return }
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var allow: UInt32 = 1
        let status = CMIOObjectSetPropertyData(
            CMIOObjectID(kCMIOObjectSystemObject),
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &allow
        )
        if status != noErr {
            logger.debug("CMIO AllowScreenCaptureDevices returned non-zero status", ["status": .public(status)])
        }
    }

    private static func discoverDeviceID(
        udid: String,
        deviceName: String,
        timeout: Duration
    ) async throws -> CMIODeviceID {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while true {
            switch matchDeviceID(udid: udid, deviceName: deviceName) {
            case let .found(id):
                return id
            case let .ambiguous(count):
                throw IOSDeviceMediaFailure.refused(
                    "Multiple USB iOS devices (\(count)) share the name '\(deviceName)'. "
                        + "Rename one device in Settings to mirror over USB."
                )
            case .notFound:
                if clock.now >= deadline {
                    throw IOSDeviceMediaFailure.unavailable(
                        "The USB iOS device '\(deviceName)' did not appear as a screen capture source. "
                            + "Reconnect the cable and retry."
                    )
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private enum MatchResult {
        case found(CMIODeviceID)
        case ambiguous(Int)
        case notFound
    }

    private static func matchDeviceID(udid: String, deviceName: String) -> MatchResult {
        let candidates = allCMIODeviceIDs().compactMap { id -> (id: CMIODeviceID, uid: String, name: String)? in
            guard stringProperty(id, selector: kCMIODevicePropertyModelUID) == "iOS Device" else { return nil }
            let uid = stringProperty(id, selector: kCMIODevicePropertyDeviceUID) ?? ""
            let name = stringProperty(id, selector: kCMIOObjectPropertyName) ?? ""
            return (id, uid, name)
        }

        let normalizedUDID = normalize(udid)
        if let byUID = candidates.first(where: {
            let uid = normalize($0.uid)
            return !uid.isEmpty && (uid.contains(normalizedUDID) || normalizedUDID.contains(uid))
        }) {
            return .found(byUID.id)
        }

        let byName = candidates.filter { $0.name == deviceName }
        if byName.count == 1 { return .found(byName[0].id) }
        if byName.count > 1 { return .ambiguous(byName.count) }
        return .notFound
    }

    private static func allCMIODeviceIDs() -> [CMIODeviceID] {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0
        else { return [] }
        let count = Int(size) / MemoryLayout<CMIODeviceID>.size
        var devices = [CMIODeviceID](repeating: 0, count: count)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, size, &used, &devices) == noErr else {
            return []
        }
        return Array(devices.prefix(Int(used) / MemoryLayout<CMIODeviceID>.size))
    }

    private static func firstInputStreamID(of deviceID: CMIODeviceID) throws -> CMIOStreamID {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
            mScope: CMIOObjectPropertyScope(kCMIODevicePropertyScopeInput),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            throw IOSDeviceMediaFailure.unavailable("The USB screen capture device exposes no video stream.")
        }
        let count = Int(size) / MemoryLayout<CMIOStreamID>.size
        var streams = [CMIOStreamID](repeating: 0, count: count)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(deviceID, &address, 0, nil, size, &used, &streams) == noErr,
              let first = streams.first, used >= MemoryLayout<CMIOStreamID>.size
        else {
            throw IOSDeviceMediaFailure.unavailable("The USB screen capture device stream list could not be read.")
        }
        return first
    }

    private static func stringProperty(_ objectID: CMIOObjectID, selector: Int) -> String? {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(selector),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        guard CMIOObjectHasProperty(objectID, &address) else { return nil }
        var size: UInt32 = 0
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(objectID, &address, 0, nil, &size) == noErr,
              size == UInt32(MemoryLayout<CFString?>.size)
        else { return nil }
        var cfString: Unmanaged<CFString>?
        guard CMIOObjectGetPropertyData(objectID, &address, 0, nil, size, &used, &cfString) == noErr,
              let value = cfString?.takeRetainedValue()
        else { return nil }
        return value as String
    }

    private static func deviceIsAlive(_ deviceID: CMIODeviceID) -> Bool {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsAlive),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var alive: UInt32 = 0
        var used: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            deviceID, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &alive
        )
        return status == noErr && alive != 0
    }

    private static func normalize(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: "-", with: "")
    }
}
#endif
