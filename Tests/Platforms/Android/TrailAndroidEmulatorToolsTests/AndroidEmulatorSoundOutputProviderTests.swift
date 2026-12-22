#if os(macOS)
import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailAndroidEmulatorTools

@Suite("Emulator sound output", .timeLimit(.minutes(1)))
struct AndroidEmulatorSoundOutputProviderTests {
    private final class Player: SoundPlaying {
        let played = AsyncStream<Data>.makeStream()
        let stopped = Mutex(false)
        func play(_ pcm: Data) { played.continuation.yield(pcm) }
        func stop() { stopped.withLock { $0 = true } }
    }

    @Test("The sound moves to the chosen output and stops in silence, on one stream from the device")
    func destinations() async throws {
        let device = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "emulation")
        let sound = AsyncThrowingStream<Data, any Error>.makeStream()
        let opened = Mutex(0)
        let players = Mutex<[String?: Player]>([:])
        let provider = AndroidEmulatorSoundOutputProvider(
            isOwned: { _ in true },
            packets: { _ in
                opened.withLock { $0 += 1 }
                return sound.stream
            },
            player: { output in
                let player = Player()
                players.withLock { $0[output] = player }
                return player
            },
            clock: FakeRuntimeClock()
        )

        #expect(try await provider.apply(.original, route: nil, deviceID: device) == nil)
        let speakers = try #require(players.withLock { $0[nil] })
        sound.continuation.yield(Data([1, 0]))
        var heard = speakers.played.stream.makeAsyncIterator()
        #expect(await heard.next() == Data([1, 0]))

        _ = try await provider.apply(.device(id: "usb"), route: nil, deviceID: device)
        #expect(speakers.stopped.withLock { $0 })
        let usb = try #require(players.withLock { $0["usb"] })
        sound.continuation.yield(Data([2, 0]))
        heard = usb.played.stream.makeAsyncIterator()
        #expect(await heard.next() == Data([2, 0]))

        _ = try await provider.apply(.silent, route: nil, deviceID: device)
        #expect(usb.stopped.withLock { $0 })
        #expect(players.withLock { $0.count } == 2)
        #expect(opened.withLock { $0 } == 1)
        await provider.stopped(deviceID: device)
    }

    @Test("An emulator of another tool keeps its own sound")
    func notOwned() async throws {
        let device = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "emulation")
        let provider = AndroidEmulatorSoundOutputProvider(
            isOwned: { _ in false }, packets: { _ in AsyncThrowingStream { $0.finish() } }, player: { _ in Player() }
        )
        #expect(await provider.support(for: device).unsupported == .startedOutsideTrail)
    }

    @Test("The meter keeps the peak for a moment and remembers when it was audible")
    func meter() {
        var meter = SoundOutputMeter()
        let half = withUnsafeBytes(of: Int16(-16_384).littleEndian) { Data($0) }
        meter.hear(half, at: 1_000_000_000)
        meter.hear(Data([0, 0]), at: 1_100_000_000)
        #expect(meter.reading(at: 1_100_000_000) == SoundOutputActivity(level: 0.5, heardAgo: 0.1))
        #expect(meter.reading(at: 3_000_000_000) == SoundOutputActivity(level: 0, heardAgo: 2))
        #expect(SoundOutputMeter().reading(at: 5) == SoundOutputActivity(level: 0))
    }
}
#endif
