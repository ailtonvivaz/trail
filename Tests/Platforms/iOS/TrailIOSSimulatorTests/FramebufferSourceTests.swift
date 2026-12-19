import CoreVideo
import Foundation
import IOSurface
import Synchronization
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("R5 iOS Simulator framebuffer source")
struct FramebufferSourceTests {
    @Test("A recording read sees a new surface without reporting damage or a display change")
    func recordingRead() throws {
        let panel = IOSSimulatorFramebufferDescriptor(identifier: "main")
        let other = IOSSimulatorFramebufferDescriptor(identifier: "other")
        let connection = FakeFramebufferConnection(
            descriptors: [panel, other],
            frames: [
                panel: try Self.frame(panel, width: 20, height: 40, seed: 1),
                other: try Self.frame(other, width: 10, height: 10, seed: 2),
            ]
        )
        let queue = DispatchQueue(label: "framebuffer-recording-test")
        let source = IOSSimulatorFramebufferSource(
            deviceUDID: "fixture", callbackQueue: queue, backend: FakeFramebufferBackend(connection: connection)
        )
        let signals = Mutex<[String]>([])
        source.select(
            nativePixelSize: try ScreenPixelSize(width: 20, height: 40),
            onUnselectedDamage: { signals.withLock { $0.append("display") } }
        )
        try queue.sync {
            try source.start(
                onFrame: { frame in signals.withLock { $0.append("frame-\(frame.seed)") } },
                onTerminal: { _ in signals.withLock { $0.append("terminal") } }
            )
            defer { source.stop() }
            let replacement = try Self.frame(panel, width: 20, height: 40, seed: 3)
            connection.replaceSurface(replacement)
            let sample = try #require(source.currentRecordingFrame())
            #expect(sample.surface === replacement.surface)
            #expect(sample.capturedAtMonotonicNanoseconds == 3)

            // With two matching panels even a private read must decline the frame.
            connection.replaceSurface(try Self.frame(other, width: 20, height: 40, seed: 4))
            #expect(source.currentRecordingFrame() == nil)
            #expect(signals.withLock { $0 } == ["frame-1"])
        }
        #expect(queue.sync { source.currentRecordingFrame() } == nil)
    }

    @Test("Initial frame picks the largest display and topology rewire replaces callbacks")
    func selectionRewireAndStop() throws {
        let small = IOSSimulatorFramebufferDescriptor(identifier: "small")
        let main = IOSSimulatorFramebufferDescriptor(identifier: "main")
        let rotated = IOSSimulatorFramebufferDescriptor(identifier: "rotated")
        let connection = FakeFramebufferConnection(
            descriptors: [small, main],
            frames: [
                small: try Self.frame(small, width: 100, height: 100, seed: 1),
                main: try Self.frame(main, width: 200, height: 400, seed: 1),
            ]
        )
        let source = IOSSimulatorFramebufferSource(
            deviceUDID: "fixture",
            callbackQueue: DispatchQueue(label: "framebuffer-test"),
            backend: FakeFramebufferBackend(connection: connection)
        )
        let received = Mutex<[IOSSimulatorFramebuffer]>([])

        try source.start(
            onFrame: { frame in received.withLock { $0.append(frame) } },
            onTerminal: { _ in }
        )
        #expect(received.withLock { $0.map(\.descriptor.identifier) } == ["main"])
        #expect(connection.activeRegistrationCount == 2)

        // A SimulatorKit frame callback is authoritative even when the live IOSurface keeps
        // both its identity and seed.
        connection.emitFrame(descriptor: main, seed: 1)
        #expect(received.withLock { $0.count } == 2)
        connection.emitFrame(descriptor: main, seed: 2)
        #expect(received.withLock { $0.count } == 3)

        let replacement = try Self.frame(main, width: 200, height: 400, seed: 2)
        connection.emitFrame(replacement)
        #expect(received.withLock { $0.count } == 4)
        #expect(received.withLock { $0.last?.surface === replacement.surface })

        connection.emitFrame(descriptor: main, seed: 2)
        #expect(received.withLock { $0.count } == 5)
        #expect(connection.descriptorReadCount == 1)

        try connection.replaceTopology(
            descriptors: [rotated],
            frames: [rotated: Self.frame(rotated, width: 400, height: 200, seed: 3)]
        )
        #expect(received.withLock { $0.last?.descriptor.identifier } == "rotated")
        #expect(connection.activeRegistrationCount == 1)

        source.stop()
        source.stop()
        #expect(connection.activeRegistrationCount == 0)
        #expect(connection.closeCount == 1)
    }

    @Test("A topology callback on a live display re-reads the surface without re-registering")
    func liveTopologyCallbackDoesNotRewire() throws {
        let main = IOSSimulatorFramebufferDescriptor(identifier: "main")
        let connection = FakeFramebufferConnection(
            descriptors: [main],
            frames: [main: try Self.frame(main, width: 200, height: 400, seed: 1)]
        )
        // Xcode 27.2 SimulatorKit re-announces surfaces after `updateIOPorts`/registration; a
        // source that rewires on that callback re-registers forever.
        let source = IOSSimulatorFramebufferSource(
            deviceUDID: "fixture",
            callbackQueue: DispatchQueue(label: "framebuffer-live-topology-test"),
            backend: FakeFramebufferBackend(connection: connection)
        )
        let received = Mutex<[IOSSimulatorFramebuffer]>([])
        try source.start(
            onFrame: { frame in received.withLock { $0.append(frame) } },
            onTerminal: { _ in }
        )
        #expect(connection.registerCount == 1)

        let swapped = try Self.frame(main, width: 400, height: 200, seed: 2)
        try connection.replaceTopology(descriptors: [main], frames: [main: swapped])

        #expect(connection.registerCount == 1)
        #expect(connection.descriptorReadCount == 1)
        #expect(received.withLock { $0.last?.surface === swapped.surface })
        source.stop()
    }

    @Test("Visual sampler emits an exact bounded luma tile")
    func visualSampler() throws {
        let descriptor = IOSSimulatorFramebufferDescriptor(identifier: "main")
        let frame = try Self.frame(descriptor, width: 64, height: 64, seed: 1, bgra: (0, 0, 255, 255))
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 32, height: 32),
            pixelSize: ScreenPixelSize(width: 64, height: 64),
            scale: 2,
            devicePhysicalOrientation: .portrait
        )

        let sample = try IOSSimulatorVisualSampler.sample(
            frame: frame,
            geometry: geometry,
            epoch: ScreenStreamEpoch(rawValue: 1),
            sequence: 1
        )

        #expect(sample.luma.count == 1_024)
        #expect(Set(sample.luma).count == 1)
        #expect(sample.luma.first == 53 || sample.luma.first == 54)
        #expect(sample.geometry == geometry)
    }

    @Test("A backend read failure terminates the source with a typed error")
    func typedBackendTerminal() throws {
        let main = IOSSimulatorFramebufferDescriptor(identifier: "main")
        let connection = FakeFramebufferConnection(
            descriptors: [main],
            frames: [main: try Self.frame(main, width: 200, height: 400, seed: 1)]
        )
        let source = IOSSimulatorFramebufferSource(
            deviceUDID: "fixture",
            callbackQueue: DispatchQueue(label: "framebuffer-terminal-test"),
            backend: FakeFramebufferBackend(connection: connection)
        )
        let terminal = Mutex<TrailError?>(nil)
        try source.start(onFrame: { _ in }, onTerminal: { error in
            terminal.withLock { $0 = error }
        })

        connection.failDescriptorReads(with: TrailError(
            code: .deviceChanged,
            message: "Framebuffer service changed."
        ))

        #expect(terminal.withLock { $0?.code } == .deviceChanged)
        #expect(connection.activeRegistrationCount == 0)
        #expect(connection.closeCount == 1)
    }

    private static func frame(
        _ descriptor: IOSSimulatorFramebufferDescriptor,
        width: Int,
        height: Int,
        seed: UInt32,
        bgra: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 255)
    ) throws -> IOSSimulatorFramebuffer {
        let properties: [CFString: Any] = [
            kIOSurfaceWidth: width,
            kIOSurfaceHeight: height,
            kIOSurfaceBytesPerElement: 4,
            kIOSurfaceBytesPerRow: width * 4,
            kIOSurfaceAllocSize: width * height * 4,
            kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA,
        ]
        let surface = try #require(IOSurfaceCreate(properties as CFDictionary))
        var observedSeed: UInt32 = 0
        #expect(IOSurfaceLock(surface, [], &observedSeed) == kIOReturnSuccess)
        let pointer = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        for pixel in 0 ..< (width * height) {
            pointer[pixel * 4] = bgra.0
            pointer[pixel * 4 + 1] = bgra.1
            pointer[pixel * 4 + 2] = bgra.2
            pointer[pixel * 4 + 3] = bgra.3
        }
        #expect(IOSurfaceUnlock(surface, [], &observedSeed) == kIOReturnSuccess)
        return .init(
            descriptor: descriptor,
            surface: surface,
            width: width,
            height: height,
            seed: seed,
            capturedAtMonotonicNanoseconds: UInt64(seed)
        )
    }
}

private struct FakeFramebufferBackend: IOSSimulatorFramebufferBackend {
    let connection: FakeFramebufferConnection

    func connect(
        deviceUDID: String,
        callbackQueue: DispatchQueue
    ) throws -> any IOSSimulatorFramebufferBackendConnection {
        connection
    }
}

private final class FakeFramebufferConnection: IOSSimulatorFramebufferBackendConnection, Sendable {
    private struct Callback: Sendable {
        let descriptor: IOSSimulatorFramebufferDescriptor
        let frame: @Sendable () -> Void
        let topology: @Sendable () -> Void
    }

    private struct State {
        var descriptors: [IOSSimulatorFramebufferDescriptor]
        var frames: [IOSSimulatorFramebufferDescriptor: IOSSimulatorFramebuffer]
        var callbacks: [IOSSimulatorFramebufferRegistration: Callback] = [:]
        var closeCount = 0
        var descriptorReadCount = 0
        var registerCount = 0
        var descriptorError: TrailError?
    }

    private let state: Mutex<State>

    init(
        descriptors: [IOSSimulatorFramebufferDescriptor],
        frames: [IOSSimulatorFramebufferDescriptor: IOSSimulatorFramebuffer]
    ) {
        state = Mutex(State(descriptors: descriptors, frames: frames))
    }

    var activeRegistrationCount: Int { state.withLock { $0.callbacks.count } }
    var closeCount: Int { state.withLock { $0.closeCount } }
    var descriptorReadCount: Int { state.withLock { $0.descriptorReadCount } }
    var registerCount: Int { state.withLock { $0.registerCount } }

    func descriptors() throws -> [IOSSimulatorFramebufferDescriptor] {
        try state.withLock {
            $0.descriptorReadCount += 1
            if let error = $0.descriptorError { throw error }
            return $0.descriptors
        }
    }

    func currentFrame(
        for descriptor: IOSSimulatorFramebufferDescriptor
    ) -> IOSSimulatorFramebuffer? {
        state.withLock { $0.frames[descriptor] }
    }

    func register(
        descriptor: IOSSimulatorFramebufferDescriptor,
        frameChanged: @escaping @Sendable () -> Void,
        topologyChanged: @escaping @Sendable () -> Void
    ) throws -> IOSSimulatorFramebufferRegistration {
        let registration = IOSSimulatorFramebufferRegistration(
            identifier: UUID().uuidString.lowercased()
        )
        state.withLock {
            $0.registerCount += 1
            $0.callbacks[registration] = Callback(
                descriptor: descriptor,
                frame: frameChanged,
                topology: topologyChanged
            )
        }
        return registration
    }

    func unregister(_ registration: IOSSimulatorFramebufferRegistration) {
        _ = state.withLock { $0.callbacks.removeValue(forKey: registration) }
    }

    func close() {
        state.withLock {
            $0.callbacks.removeAll()
            $0.closeCount += 1
        }
    }

    func emitFrame(descriptor: IOSSimulatorFramebufferDescriptor, seed: UInt32) {
        let callbacks = state.withLock { state -> [@Sendable () -> Void] in
            if let old = state.frames[descriptor] {
                state.frames[descriptor] = .init(
                    descriptor: descriptor,
                    surface: old.surface,
                    width: old.width,
                    height: old.height,
                    seed: seed,
                    capturedAtMonotonicNanoseconds: UInt64(seed)
                )
            }
            return state.callbacks.values
                .filter { $0.descriptor == descriptor }
                .map(\.frame)
        }
        callbacks.forEach { $0() }
    }

    func emitFrame(_ frame: IOSSimulatorFramebuffer) {
        let callbacks = state.withLock { state -> [@Sendable () -> Void] in
            state.frames[frame.descriptor] = frame
            return state.callbacks.values
                .filter { $0.descriptor == frame.descriptor }
                .map(\.frame)
        }
        callbacks.forEach { $0() }
    }

    func replaceSurface(_ frame: IOSSimulatorFramebuffer) {
        state.withLock { $0.frames[frame.descriptor] = frame }
    }

    func replaceTopology(
        descriptors: [IOSSimulatorFramebufferDescriptor],
        frames: [IOSSimulatorFramebufferDescriptor: IOSSimulatorFramebuffer]
    ) throws {
        let callback = state.withLock { state -> (@Sendable () -> Void)? in
            state.descriptors = descriptors
            state.frames = frames
            return state.callbacks.values.first?.topology
        }
        callback?()
    }

    func failDescriptorReads(with error: TrailError) {
        let callback = state.withLock { state -> (@Sendable () -> Void)? in
            // A replaced framebuffer service also stops yielding surfaces for old descriptors.
            state.descriptorError = error
            state.frames.removeAll()
            return state.callbacks.values.first?.topology
        }
        callback?()
    }
}

extension FramebufferSourceTests {
    @Test("A foldable streams only its lit panel and reports damage on the other one")
    func foldablePanelSelection() throws {
        let cover = IOSSimulatorFramebufferDescriptor(identifier: "cover")
        let inner = IOSSimulatorFramebufferDescriptor(identifier: "inner")
        // iPhone Duo unfolded: the inner IOSurface is already upright (2853×2007) while XCTest
        // measures the native buffer one pixel short and portrait (2006×2852).
        let connection = FakeFramebufferConnection(
            descriptors: [cover, inner],
            frames: [
                cover: try Self.frame(cover, width: 1398, height: 2034, seed: 1),
                inner: try Self.frame(inner, width: 2853, height: 2007, seed: 1),
            ]
        )
        let queue = DispatchQueue(label: "framebuffer-foldable-test")
        let source = IOSSimulatorFramebufferSource(
            deviceUDID: "fixture",
            callbackQueue: queue,
            backend: FakeFramebufferBackend(connection: connection)
        )
        let received = Mutex<[String]>([])
        let unselectedDamage = Mutex(0)
        source.select(
            nativePixelSize: try ScreenPixelSize(width: 1398, height: 2034),
            onUnselectedDamage: { unselectedDamage.withLock { $0 += 1 } }
        )
        queue.sync {}
        try source.start(
            onFrame: { frame in received.withLock { $0.append(frame.descriptor.identifier) } },
            onTerminal: { _ in }
        )
        // The larger inner panel is dark: it must not win the selection by area.
        #expect(received.withLock { $0.last } == "cover")

        connection.emitFrame(descriptor: inner, seed: 2)
        #expect(unselectedDamage.withLock { $0 } == 1)
        #expect(received.withLock { $0.last } == "cover")

        source.select(
            nativePixelSize: try ScreenPixelSize(width: 2006, height: 2852),
            onUnselectedDamage: { unselectedDamage.withLock { $0 += 1 } }
        )
        queue.sync {}
        #expect(received.withLock { $0.last } == "inner")

        // Unbound (single-panel geometry): the largest framebuffer, as before.
        source.select(nativePixelSize: nil, onUnselectedDamage: nil)
        queue.sync {}
        connection.emitFrame(descriptor: cover, seed: 3)
        #expect(received.withLock { $0.last } == "inner")
        #expect(unselectedDamage.withLock { $0 } == 1)
        source.stop()
    }

    @Test("Panel identity tolerates XCTest's one-pixel shortfall in either orientation")
    func panelShapeMatching() throws {
        let descriptor = IOSSimulatorFramebufferDescriptor(identifier: "inner")
        let upright = try Self.frame(descriptor, width: 2853, height: 2007, seed: 1)
        let native = try ScreenPixelSize(width: 2006, height: 2852)
        #expect(IOSSimulatorFramebufferSource.matches(upright, native))
        #expect(!IOSSimulatorFramebufferSource.matches(
            upright,
            try ScreenPixelSize(width: 1398, height: 2034)
        ))
        let twin = try Self.frame(
            IOSSimulatorFramebufferDescriptor(identifier: "twin"),
            width: 2007,
            height: 2853,
            seed: 1
        )
        // Two candidates of the selected shape are ambiguous: never guess a panel.
        #expect(IOSSimulatorFramebufferSource.pick([upright, twin], selected: native) == nil)
        #expect(IOSSimulatorFramebufferSource.pick([upright], selected: native)?.width == 2853)
    }
}
