import CoreAudio
import CoreAudio.AudioServerPlugIn
import Foundation
import Testing
@testable import TrailIOSSimulatorTools

/// The driver's own code, compiled and called in this process as Core Audio calls it. Nothing is installed.
/// One at a time: every `PlugIn` is the same loaded driver, with its one set of clocks and levels.
@Suite("Trail Microphone plug-in", .serialized)
struct TrailMicrophonePlugInTests {
    @Test("It publishes the input, its hidden feed and a visible silent output")
    func devices() throws {
        let plugIn = try PlugIn()
        let devices = try plugIn.devices()

        #expect(try devices.map(plugIn.uid) == [
            TrailMicrophoneDriver.deviceUID, TrailMicrophoneDriver.feedUID, TrailMicrophoneDriver.silentUID,
        ])
        // A simulator only takes a visible device that can be the default in its scope; it plays on the
        // Mac's speakers instead of a hidden one.
        #expect(try devices.map { try plugIn.number($0, kAudioDevicePropertyIsHidden) } == [0, 1, 0])
        let canBeDefault = kAudioDevicePropertyDeviceCanBeDefaultDevice
        #expect(try devices.map { try plugIn.number($0, canBeDefault, kAudioObjectPropertyScopeInput) } == [1, 0, 0])
        #expect(try devices.map { try plugIn.number($0, canBeDefault, kAudioObjectPropertyScopeOutput) } == [0, 0, 1])
        #expect(try devices.map { try plugIn.number($0, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice) } == [0, 0, 0])
    }

    @Test("Playing into the silent output never makes the microphone look in use")
    func silentOutputIsIndependent() throws {
        let plugIn = try PlugIn()
        let devices = try plugIn.devices()
        let running = { try devices.map { try plugIn.number($0, kAudioDevicePropertyDeviceIsRunning) } }

        try plugIn.start(devices[2])
        #expect(try running() == [0, 0, 1])
        try plugIn.start(devices[1])
        try plugIn.stop(devices[2])
        #expect(try running() == [1, 1, 0])
        try plugIn.stop(devices[1])
        #expect(try running() == [0, 0, 0])
    }

    @Test("What plays into the silent output goes nowhere; the feed still reaches the microphone")
    func silentOutputDiscards() throws {
        let plugIn = try PlugIn()
        let devices = try plugIn.devices()
        for device in devices { try plugIn.start(device) }
        defer { for device in devices { try? plugIn.stop(device) } }

        try plugIn.write(0.5, to: devices[2], at: 48_000)
        #expect(try plugIn.read(from: devices[0], at: 48_000) == 0)
        try plugIn.write(0.25, to: devices[1], at: 48_000)
        #expect(try plugIn.read(from: devices[0], at: 48_000) == 0.25)
    }

    @Test("The silent output tells how loud each process is, apart from the others")
    func silentOutputLevels() throws {
        let plugIn = try PlugIn()
        let silent = try plugIn.devices()[2]
        try plugIn.start(silent)
        defer { try? plugIn.stop(silent) }
        let clients: [(id: UInt32, pid: pid_t)] = [(7, 701), (8, 802), (9, 903)]
        for client in clients { try plugIn.addClient(client.id, pid: client.pid, to: silent) }
        defer { for client in clients { try? plugIn.removeClient(client.id, from: silent) } }
        #expect(try plugIn.levels(silent) == [.init(pid: 701, peak: 0, heard: false), .init(pid: 802, peak: 0, heard: false),
                                              .init(pid: 903, peak: 0, heard: false)])

        // Open and silent, as VoiceOver between two phrases.
        try plugIn.play(0, as: 8, into: silent)
        // A peak lasts 100 ms at least: play again when this process was held longer than that.
        var levels: [PlugIn.Level] = []
        for _ in 0..<50 where levels.first?.peak != 0.5 {
            try plugIn.play(-0.5, as: 7, into: silent)
            levels = try plugIn.levels(silent)
        }
        #expect(levels == [.init(pid: 701, peak: 0.5, heard: true), .init(pid: 802, peak: 0, heard: false),
                                              .init(pid: 903, peak: 0, heard: false)])

        try plugIn.removeClient(7, from: silent)
        #expect(try plugIn.levels(silent).map(\.pid) == [802, 903])
    }
}

private final class PlugIn {
    typealias Reference = AudioServerPlugInDriverRef
    private typealias Factory = @convention(c) (CFAllocator?, CFUUID) -> UnsafeMutableRawPointer?

    /// Compiled once for the suite, for this Mac's architecture.
    private static let library = Result<URL, any Error> {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("trail-plug-in-\(UUID().uuidString)")
        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        clang.arguments = [
            "--sdk", "macosx", "clang", "-std=c17", "-O0", "-Wall", "-Werror", "-fblocks", "-bundle", "-fvisibility=hidden",
            root.appendingPathComponent("ios/TrailMicrophone/TrailMicrophone.c").path,
            "-framework", "CoreAudio", "-framework", "CoreFoundation", "-o", output.path,
        ]
        try clang.run()
        clang.waitUntilExit()
        guard clang.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        return output
    }

    private let reference: Reference
    private var table: AudioServerPlugInDriverInterface { reference.pointee!.pointee }

    init() throws {
        let handle = try #require(dlopen(try Self.library.get().path, RTLD_NOW))
        let factory = unsafeBitCast(try #require(dlsym(handle, "TrailMicrophoneFactory")), to: Factory.self)
        let type = CFUUIDCreateFromString(nil, "443ABAB8-E7B3-491A-B985-BEB9187030DB" as CFString)!
        reference = try #require(factory(nil, type)).assumingMemoryBound(to: UnsafeMutablePointer<AudioServerPlugInDriverInterface>?.self)
        // The driver never calls the host back, so an empty one will do.
        let host = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AudioServerPlugInHostInterface>.size,
            alignment: MemoryLayout<AudioServerPlugInHostInterface>.alignment
        )
        defer { host.deallocate() }
        host.initializeMemory(as: UInt8.self, repeating: 0, count: MemoryLayout<AudioServerPlugInHostInterface>.size)
        try check(table.Initialize(reference, host.assumingMemoryBound(to: AudioServerPlugInHostInterface.self)))
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    private func get<Value>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope,
        into value: inout Value, capacity: Int = MemoryLayout<Value>.size
    ) throws -> Int {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var used = UInt32(0)
        try withUnsafeMutablePointer(to: &value) {
            try check(table.GetPropertyData(reference, object, 0, &address, 0, nil, UInt32(capacity), &used, $0))
        }
        return Int(used)
    }

    func devices() throws -> [AudioObjectID] {
        var ids: (AudioObjectID, AudioObjectID, AudioObjectID) = (0, 0, 0)
        let used = try get(AudioObjectID(kAudioObjectPlugInObject), kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, into: &ids)
        #expect(used == 3 * MemoryLayout<AudioObjectID>.size)
        return [ids.0, ids.1, ids.2]
    }

    func uid(_ device: AudioObjectID) throws -> String {
        var uid = "" as CFString
        _ = try get(device, kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, into: &uid)
        return uid as String
    }

    func number(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> UInt32 {
        var value = UInt32(0)
        _ = try get(object, selector, scope, into: &value)
        return value
    }

    struct Level: Equatable {
        var pid: Int
        var peak: Double
        var heard: Bool
    }

    /// The driver's own property, as `AudioObjectGetPropertyData` returns it.
    func levels(_ device: AudioObjectID) throws -> [Level] {
        var list: Unmanaged<CFPropertyList>?
        _ = try get(device, 0x746C_766C /* 'tlvl' */, kAudioObjectPropertyScopeGlobal, into: &list)
        let levels = try #require(list?.takeRetainedValue() as? [[String: Double]])
        return try levels.map { .init(pid: Int(try #require($0["pid"])), peak: try #require($0["peak"]), heard: $0["heard"] != nil) }
    }

    func addClient(_ id: UInt32, pid: pid_t, to device: AudioObjectID) throws {
        var info = AudioServerPlugInClientInfo(mClientID: id, mProcessID: pid, mIsNativeEndian: true, mBundleID: nil)
        try check(table.AddDeviceClient(reference, device, &info))
    }

    func removeClient(_ id: UInt32, from device: AudioObjectID) throws {
        var info = AudioServerPlugInClientInfo(mClientID: id, mProcessID: 0, mIsNativeEndian: true, mBundleID: nil)
        try check(table.RemoveDeviceClient(reference, device, &info))
    }

    /// One client's own sound, before the mix.
    func play(_ sample: Float, as client: UInt32, into device: AudioObjectID) throws {
        var frame = SIMD2<Float>(sample, 0)
        var cycle = AudioServerPlugInIOCycleInfo()
        try check(table.DoIOOperation(
            reference, device, try stream(device, kAudioObjectPropertyScopeOutput), client,
            AudioServerPlugInIOOperation.processOutput.rawValue, 1, &cycle, &frame, nil
        ))
    }

    func start(_ device: AudioObjectID) throws { try check(table.StartIO(reference, device, 0)) }
    func stop(_ device: AudioObjectID) throws { try check(table.StopIO(reference, device, 0)) }

    private func stream(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) throws -> AudioObjectID {
        try number(device, kAudioDevicePropertyStreams, scope)
    }

    func write(_ sample: Float, to device: AudioObjectID, at time: Float64) throws {
        var frame = SIMD2<Float>(sample, sample)
        var cycle = AudioServerPlugInIOCycleInfo()
        cycle.mOutputTime.mSampleTime = time
        try check(table.DoIOOperation(
            reference, device, try stream(device, kAudioObjectPropertyScopeOutput), 0,
            AudioServerPlugInIOOperation.writeMix.rawValue, 1, &cycle, &frame, nil
        ))
    }

    /// The frame the input returns for what was written at `time`.
    func read(from device: AudioObjectID, at time: Float64) throws -> Float {
        var frame = SIMD2<Float>(-1, -1)
        var cycle = AudioServerPlugInIOCycleInfo()
        cycle.mInputTime.mSampleTime = time + Float64(try number(device, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput))
        try check(table.DoIOOperation(
            reference, device, try stream(device, kAudioObjectPropertyScopeInput), 0,
            AudioServerPlugInIOOperation.readInput.rawValue, 1, &cycle, &frame, nil
        ))
        return frame.x
    }
}
