#if canImport(AVFoundation)
import AVFoundation
import Foundation
import Synchronization
import Testing
import TrailAndroidEmulatorControl
import TrailRuntime
import TrailScreenRecording

@testable import TrailAndroidEmulator

@Suite("Android Emulator sound source")
struct AndroidEmulatorAudioSourceTests {
    // Regression: an Emulator stream that sent nothing produced a "recorded" track that was all silence.
    @Test("No packets means unavailable regardless of when the stream stops", arguments: [true, false])
    func stoppingWithoutPacketsIsUnavailable(stopFirst: Bool) async throws {
        let directory = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try makeWriter(directory: directory)
        let (stream, continuation) = AsyncThrowingStream<AndroidEmulatorAudioPacket, any Error>.makeStream()
        defer { continuation.finish() }
        let source = AndroidEmulatorAudioSource(serial: "emulator-5554") { stream }

        source.begin()
        source.attach(writer)
        if stopFirst { await source.stop() }

        // On a normal recording stop the writer closes before the recorder detaches the source.
        let sound = await writer.finish(endingAtOffset: 1_000_000_000)
        await source.stop()
        #expect(sound == .unavailable(.captureFailed))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(ScreenAudioWriter.fileName).path))
    }

    @Test("Only packets delivered to the recording count, including silent PCM",
          .timeLimit(.minutes(1)), arguments: [true, false], [UInt8(0), 0x10])
    func packetsAfterQuietStartAreWritten(attached: Bool, sample: UInt8) async throws {
        let directory = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try makeWriter(directory: directory)
        let (packets, guest) = AsyncStream<AndroidEmulatorAudioPacket>.makeStream()
        let (requests, stream) = AsyncStream<Void>.makeStream()
        defer {
            guest.finish()
            stream.finish()
        }
        let source = AndroidEmulatorAudioSource(serial: "emulator-5554") {
            AsyncThrowingStream(unfolding: {
                stream.yield(())
                return await packets.first { _ in true }
            })
        }
        var demand = requests.makeAsyncIterator()
        source.begin()
        _ = await demand.next()
        if attached { source.attach(writer) }

        // The next read request signals that the source handled the packet.
        guest.yield(.init(pcm: Data(repeating: sample, count: 19_200), timestampMicroseconds: 0))
        _ = await demand.next()
        if !attached { source.attach(writer) }
        await source.stop()

        let sound = await writer.finish(endingAtOffset: 1_000_000_000)
        guard attached else {
            #expect(sound == .unavailable(.captureFailed))
            return
        }
        guard case .recorded = sound else {
            Issue.record("Expected the guest's audio to be recorded, got \(sound)")
            return
        }
    }

    // Regression test for https://github.com/ailtonvivaz/trail/issues/87
    @Test("Packets that swing around their time continue the sound; only a real pause moves it")
    func jitterOpensNoSilence() {
        var stamps = AndroidEmulatorAudioStamps(sampleRate: 48_000)
        // 10 ms packets handed over up to 12 ms late or early, then 100 ms of nothing.
        let handedOver: [UInt64] = [1_000_000, 1_022_000, 1_013_000, 1_042_000, 1_028_000, 1_150_000, 1_172_000]
        #expect(handedOver.map { stamps.steady($0, frames: 480) }
            == [1_000_000, 1_010_000, 1_020_000, 1_030_000, 1_040_000, 1_150_000, 1_160_000])
    }

    // Regression test for https://github.com/ailtonvivaz/trail/issues/87
    @Test("Late packets of continuous sound leave no silence in the recorded file", .timeLimit(.minutes(1)))
    func latePacketsRecordWithoutHoles() async throws {
        let directory = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let zero: UInt64 = 5_000_000_000
        let writer = try makeWriter(directory: directory, hostNow: { zero })
        // 500 ms of a 1 kHz tone in 10 ms packets; every tenth is stamped 20 ms late.
        let tone = (0 ..< 480).flatMap { frame -> [Int16] in
            let phase = 2 * Double.pi * Double(frame) / 48
            let value = Int16(12_000 * sin(phase))
            return [value, value]
        }
        let pcm = tone.withUnsafeBytes { Data($0) }
        let packets: [AndroidEmulatorAudioPacket] = (0 ..< 50).map { index in
            let late = index % 10 == 5 ? 20_000 : 0
            return AndroidEmulatorAudioPacket(pcm: pcm, timestampMicroseconds: UInt64(index * 10_000 + late))
        }
        let pending = Mutex(packets[...])
        let (drained, drain) = AsyncStream<Void>.makeStream()
        let (idle, hold) = AsyncStream<AndroidEmulatorAudioPacket>.makeStream()
        defer { hold.finish() }
        let source = AndroidEmulatorAudioSource(serial: "emulator-5554", hostNow: { zero + 10_000_000 }) {
            AsyncThrowingStream(unfolding: {
                if let packet = pending.withLock({ $0.popFirst() }) { return packet }
                // Asking for one more means the source handled the last one.
                drain.yield(())
                return await idle.first { _ in true }
            })
        }
        source.attach(writer)
        source.begin()
        _ = await drained.first { _ in true }
        await source.stop()
        guard case .recorded = await writer.finish(endingAtOffset: 500_000_000) else {
            Issue.record("Expected the tone to be recorded")
            return
        }

        let file = try AVAudioFile(forReading: directory.appendingPathComponent(ScreenAudioWriter.fileName))
        let buffer = try #require(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = UnsafeBufferPointer(start: try #require(buffer.floatChannelData)[0], count: Int(buffer.frameLength))
        // 5 ms windows, away from the encoder's edges: the tone is about 0.26 RMS in all of them.
        let quiet = stride(from: 2_400, to: 21_600, by: 240).filter { (start: Int) -> Bool in
            var power: Float = 0
            for sample in samples[start ..< start + 240] { power += sample * sample }
            return (power / 240).squareRoot() < 0.13
        }
        #expect(quiet == [])
    }

    @Test("The running Emulator's audio output is read from its ini, hardware-qemu.ini first")
    func audioOutputParsing() throws {
        #expect(AndroidEmulatorAudioOutput.parse(ini: "hw.audioInput=no\nhw.audioOutput=no\n") == false)
        #expect(AndroidEmulatorAudioOutput.parse(ini: "hw.audioOutput = true\n") == true)
        #expect(AndroidEmulatorAudioOutput.parse(ini: "hw.audioOutput=yes") == true)
        #expect(AndroidEmulatorAudioOutput.parse(ini: "hw.lcd.width=1080\n") == nil)

        let avd = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: avd) }
        try "hw.audioOutput=no\n".write(to: avd.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
        #expect(AndroidEmulatorAudioOutput.isOn(avdDirectory: avd) == false)
        try "hw.audioOutput = true\n".write(
            to: avd.appendingPathComponent("hardware-qemu.ini"), atomically: true, encoding: .utf8)
        #expect(AndroidEmulatorAudioOutput.isOn(avdDirectory: avd) == true)
    }

    @Test("The running Emulator's hardware keyboard is read from its ini, hardware-qemu.ini first")
    func hardwareKeyboardParsing() throws {
        let avd = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: avd) }
        #expect(AndroidEmulatorHardwareKeyboard.isOn(avdDirectory: avd) == nil)
        try "hw.keyboard=yes\nhw.keyboard.lid=yes\n".write(
            to: avd.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
        #expect(AndroidEmulatorHardwareKeyboard.isOn(avdDirectory: avd) == true)
        try "hw.keyboard.lid = true\nhw.keyboard = false\n".write(
            to: avd.appendingPathComponent("hardware-qemu.ini"), atomically: true, encoding: .utf8)
        #expect(AndroidEmulatorHardwareKeyboard.isOn(avdDirectory: avd) == false)
    }

    private func makeWriter(
        directory: URL,
        hostNow: @escaping @Sendable () -> UInt64 = ScreenAudioHostTime.now
    ) throws -> ScreenAudioWriter {
        let zero: UInt64 = 5_000_000_000
        let timeline = try ScreenVideoTimeline(
            url: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
            startedAtMonotonicNanoseconds: zero
        )
        return ScreenAudioWriter(directory: directory, timeline: timeline, clock: StillClock(now: zero), hostNow: hostNow)
    }
}

/// A recording clock that stays where it is put.
private struct StillClock: RuntimeClock {
    private let value: UInt64

    init(now: UInt64) {
        value = now
    }

    func now() -> UInt64 { value }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {}
}
#endif
