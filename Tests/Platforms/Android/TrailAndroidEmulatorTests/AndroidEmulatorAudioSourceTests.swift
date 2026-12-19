#if canImport(AVFoundation)
import Foundation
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

    private func makeWriter(directory: URL) throws -> ScreenAudioWriter {
        let zero: UInt64 = 5_000_000_000
        let timeline = try ScreenVideoTimeline(
            url: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
            startedAtMonotonicNanoseconds: zero
        )
        return ScreenAudioWriter(directory: directory, timeline: timeline, clock: StillClock(now: zero))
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
