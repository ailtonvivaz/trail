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
    @Test("Stopping before the first packet makes the sound unavailable")
    func stoppingWithoutPacketsIsUnavailable() async throws {
        let directory = makeSetupTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try makeWriter(directory: directory)
        let (stream, continuation) = AsyncThrowingStream<AndroidEmulatorAudioPacket, any Error>.makeStream()
        defer { continuation.finish() }
        let source = AndroidEmulatorAudioSource(serial: "emulator-5554") { stream }

        source.begin()
        source.attach(writer)
        await source.stop()

        let sound = await writer.finish(endingAtOffset: 1_000_000_000)
        #expect(sound == .unavailable(.captureFailed))
    }

    @Test("Audio reaches the writer when the guest starts playing after the stream opens", .timeLimit(.minutes(1)))
    func packetsAfterQuietStartAreWritten() async throws {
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
        source.attach(writer)

        // Once the guest plays, the next read request signals that its first packet reached the writer.
        guest.yield(.init(pcm: Data(repeating: 0x10, count: 19_200), timestampMicroseconds: 0))
        guest.finish()
        _ = await demand.next()
        await source.stop()

        let sound = await writer.finish(endingAtOffset: 1_000_000_000)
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
