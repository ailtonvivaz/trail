import CoreVideo
import Foundation
import IOSurface
import Synchronization
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("R5 SimulatorKit framebuffer backend")
struct SimulatorKitFramebufferBackendTests {
    @Test(
        "Private-framework and selector drift fail as typed capabilities",
        arguments: SimulatorKitBackendFailure.toolchainFailures
    )
    fileprivate func typedToolchainFailure(failure: SimulatorKitBackendFailure) throws {
        let fixture = try SimulatorKitRuntimeFixture(failure: failure)
        let backend = SimulatorKitFramebufferBackend(runtime: fixture.runtime)

        do {
            let connection = try backend.connect(
                deviceUDID: "00000000-0000-0000-0000-000000000001",
                callbackQueue: DispatchQueue(label: "framebuffer-backend-failure-test")
            )
            defer { connection.close() }
            _ = try connection.descriptors()
            Issue.record("Expected injected SimulatorKit failure: \(failure.testDescription)")
        } catch let error as TrailError {
            #expect(error.code == failure.expectedCode)
            #expect(error.retryable == failure.expectedRetryable)
        } catch {
            Issue.record("Expected TrailError, received \(String(describing: error))")
        }
    }

    @Test("Callback and source gauges mirror live registrations exactly")
    func registrationGaugesAreExact() throws {
        let fixture = try SimulatorKitRuntimeFixture(failure: nil, descriptorCount: 2)
        let metricsRecorder = ScreenStreamProducerMetricsRecorder()
        let epoch = try ScreenStreamEpoch(rawValue: 1)
        metricsRecorder.beginEpoch(epoch)
        let backend = SimulatorKitFramebufferBackend(
            metricsRecorder: metricsRecorder,
            runtime: fixture.runtime
        )
        let connection = try backend.connect(
            deviceUDID: "00000000-0000-0000-0000-000000000001",
            callbackQueue: DispatchQueue(label: "framebuffer-backend-gauge-test")
        )

        var statistics = metricsRecorder.snapshot(epoch: epoch)
        #expect(statistics.activeSourceCount == 1)
        #expect(statistics.registeredFramebufferCallbackCount == 0)

        let descriptors = try connection.descriptors()
        #expect(descriptors.count == 2)
        let registrations = try descriptors.map { descriptor in
            try connection.register(
                descriptor: descriptor,
                frameChanged: {},
                topologyChanged: {}
            )
        }
        statistics = metricsRecorder.snapshot(epoch: epoch)
        #expect(statistics.registeredFramebufferCallbackCount == 2)

        connection.unregister(registrations[0])
        statistics = metricsRecorder.snapshot(epoch: epoch)
        #expect(statistics.registeredFramebufferCallbackCount == 1)
        #expect(fixture.unregisterCount == 1)

        connection.close()
        connection.close()
        statistics = metricsRecorder.snapshot(epoch: epoch)
        #expect(statistics.activeSourceCount == 0)
        #expect(statistics.registeredFramebufferCallbackCount == 0)
        #expect(fixture.unregisterCount == 2)
    }

    @Test(
        "A synchronous registration callback materializes the first surface without reentrant deadlock",
        .timeLimit(.minutes(1))
    )
    func registrationMaterializesFirstSurface() throws {
        let fixture = try SimulatorKitRuntimeFixture(
            failure: nil,
            surfaceRequiresRegistration: true,
            invokeFrameSynchronouslyOnRegister: true
        )
        let metricsRecorder = ScreenStreamProducerMetricsRecorder()
        let epoch = try ScreenStreamEpoch(rawValue: 1)
        metricsRecorder.beginEpoch(epoch)
        let callbackQueue = DispatchQueue(label: "framebuffer-backend-reentrant-test")
        let source = IOSSimulatorFramebufferSource(
            deviceUDID: "00000000-0000-0000-0000-000000000001",
            callbackQueue: callbackQueue,
            backend: SimulatorKitFramebufferBackend(
                metricsRecorder: metricsRecorder,
                runtime: fixture.runtime
            )
        )
        let receivedDuringForeignRegistration = Mutex<[Bool]>([])

        try source.start(
            onFrame: { _ in
                receivedDuringForeignRegistration.withLock {
                    $0.append(fixture.isRegisteringCallbacks)
                }
            },
            onTerminal: { error in
                Issue.record("Unexpected terminal error: \(error)")
            }
        )
        callbackQueue.sync {}

        let registrationFrames = receivedDuringForeignRegistration.withLock { $0 }
        #expect(!registrationFrames.isEmpty)
        #expect(registrationFrames.allSatisfy { !$0 })
        #expect(fixture.activeRegistrationCount == 1)
        var statistics = metricsRecorder.snapshot(epoch: epoch)
        #expect(statistics.activeSourceCount == 1)
        #expect(statistics.registeredFramebufferCallbackCount == 1)

        source.stop()
        statistics = metricsRecorder.snapshot(epoch: epoch)
        #expect(statistics.activeSourceCount == 0)
        #expect(statistics.registeredFramebufferCallbackCount == 0)
        #expect(fixture.activeRegistrationCount == 0)
        #expect(fixture.unregisterCount == 1)
    }

    @Test(
        "Frame callbacks are globally bounded and retain only the latest delivery",
        .timeLimit(.minutes(1))
    )
    func frameCallbacksAreBoundedLatestWins() throws {
        let fixture = try SimulatorKitRuntimeFixture(failure: nil, descriptorCount: 2)
        let callbackQueue = DispatchQueue(label: "framebuffer-backend-coalescing-test")
        let backend = SimulatorKitFramebufferBackend(runtime: fixture.runtime)
        let connection = try backend.connect(
            deviceUDID: "00000000-0000-0000-0000-000000000001",
            callbackQueue: callbackQueue
        )
        defer { connection.close() }
        let descriptors = try connection.descriptors()
        #expect(descriptors.count == 2)

        let events = Mutex<[String]>([])
        let firstDeliveryCount = Mutex(0)
        let latestDelivered = DispatchSemaphore(value: 0)
        _ = try connection.register(
            descriptor: descriptors[0],
            frameChanged: {
                events.withLock { $0.append("first") }
                let shouldInjectDuringDelivery = firstDeliveryCount.withLock { count in
                    count += 1
                    return count == 1
                }
                if shouldInjectDuringDelivery {
                    for index in 0 ..< 1_000 {
                        fixture.emitFrame(
                            descriptor: descriptors[index.isMultiple(of: 2) ? 0 : 1]
                        )
                    }
                    fixture.emitFrame(descriptor: descriptors[1])
                }
            },
            topologyChanged: {}
        )
        _ = try connection.register(
            descriptor: descriptors[1],
            frameChanged: {
                events.withLock { $0.append("latest") }
                latestDelivered.signal()
            },
            topologyChanged: {}
        )

        let releaseQueue = DispatchSemaphore(value: 0)
        let queueBlocked = DispatchSemaphore(value: 0)
        callbackQueue.async {
            queueBlocked.signal()
            releaseQueue.wait()
        }
        // A hang guard, not a budget: a dispatch queue on a loaded machine can take over a second.
        #expect(queueBlocked.wait(timeout: .now() + 30) == .success)

        for index in 0 ..< 1_000 {
            fixture.emitFrame(descriptor: descriptors[index.isMultiple(of: 2) ? 1 : 0])
        }
        fixture.emitFrame(descriptor: descriptors[0])
        callbackQueue.async {
            events.withLock { $0.append("queue-tail") }
        }
        releaseQueue.signal()
        #expect(latestDelivered.wait(timeout: .now() + 30) == .success)
        callbackQueue.sync {}

        #expect(events.withLock { $0 } == ["first", "queue-tail", "latest"])
    }

    @Test("A permanently absent post-registration surface fails typed and leaves no source")
    func absentSurfaceCleansUp() throws {
        let fixture = try SimulatorKitRuntimeFixture(failure: .surfaceAbsent)
        let metricsRecorder = ScreenStreamProducerMetricsRecorder()
        let epoch = try ScreenStreamEpoch(rawValue: 1)
        metricsRecorder.beginEpoch(epoch)
        let source = IOSSimulatorFramebufferSource(
            deviceUDID: "00000000-0000-0000-0000-000000000001",
            callbackQueue: DispatchQueue(label: "framebuffer-backend-absent-surface-test"),
            backend: SimulatorKitFramebufferBackend(
                metricsRecorder: metricsRecorder,
                runtime: fixture.runtime
            )
        )

        do {
            try source.start(onFrame: { _ in }, onTerminal: { _ in })
            Issue.record("Expected the missing post-registration surface to fail startup.")
        } catch let error as TrailError {
            #expect(error.code == .deviceChanged)
            #expect(error.retryable)
        } catch {
            Issue.record("Expected TrailError, received \(String(describing: error))")
        }

        let statistics = metricsRecorder.snapshot(epoch: epoch)
        #expect(statistics.activeSourceCount == 0)
        #expect(statistics.registeredFramebufferCallbackCount == 0)
        #expect(fixture.activeRegistrationCount == 0)
        #expect(fixture.unregisterCount == 1)
    }
}

private enum SimulatorKitBackendFailure: String, CaseIterable, Sendable,
    CustomTestStringConvertible
{
    case frameworkAbsent
    case selectorAbsent
    case deviceAbsent
    case surfaceAbsent
    case selectorChanged

    static let toolchainFailures: [Self] = [
        .frameworkAbsent,
        .selectorAbsent,
        .deviceAbsent,
        .selectorChanged,
    ]

    var testDescription: String { rawValue }

    var expectedCode: TrailErrorCode {
        switch self {
        case .frameworkAbsent, .selectorAbsent, .selectorChanged:
            .capabilityUnavailable
        case .deviceAbsent:
            .deviceNotFound
        case .surfaceAbsent:
            .deviceChanged
        }
    }

    var expectedRetryable: Bool {
        self == .surfaceAbsent
    }
}

private final class SimulatorKitRuntimeFixture: @unchecked Sendable {
    private let failure: SimulatorKitBackendFailure?
    private let device = NSObject()
    private let ioClient = NSObject()
    private let descriptors: [NSObject]
    private let surface: IOSurface
    private let unregistrations = Mutex(0)
    private let activeRegistrations = Mutex(0)
    private let registeringCallbacks = Mutex(false)
    private let frameCallbacks = Mutex<[String: @Sendable () -> Void]>([:])
    private let surfaceRequiresRegistration: Bool
    private let invokeFrameSynchronouslyOnRegister: Bool

    init(
        failure: SimulatorKitBackendFailure?,
        descriptorCount: Int = 1,
        surfaceRequiresRegistration: Bool = false,
        invokeFrameSynchronouslyOnRegister: Bool = false
    ) throws {
        self.failure = failure
        self.surfaceRequiresRegistration = surfaceRequiresRegistration
        self.invokeFrameSynchronouslyOnRegister = invokeFrameSynchronouslyOnRegister
        descriptors = (0 ..< descriptorCount).map { _ in NSObject() }
        let properties: [CFString: Any] = [
            kIOSurfaceWidth: 4,
            kIOSurfaceHeight: 3,
            kIOSurfaceBytesPerElement: 4,
            kIOSurfaceBytesPerRow: 16,
            kIOSurfaceAllocSize: 48,
            kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA,
        ]
        surface = try #require(IOSurfaceCreate(properties as CFDictionary))
    }

    var unregisterCount: Int {
        unregistrations.withLock { $0 }
    }

    var activeRegistrationCount: Int {
        activeRegistrations.withLock { $0 }
    }

    var isRegisteringCallbacks: Bool {
        registeringCallbacks.withLock { $0 }
    }

    func emitFrame(descriptor: IOSSimulatorFramebufferDescriptor) {
        let callback = frameCallbacks.withLock { $0[descriptor.identifier] }
        callback?()
    }

    var runtime: SimulatorKitFramebufferRuntime {
        SimulatorKitFramebufferRuntime(
            loadFrameworks: { [self] in
                if failure == .frameworkAbsent {
                    throw Self.capability("Injected missing CoreSimulator framework.")
                }
                return "/Injected/Xcode/Contents/Developer"
            },
            resolveDevice: { [self] _, _ in
                if failure == .selectorAbsent {
                    throw Self.capability("Injected missing service-context selector.")
                }
                if failure == .deviceAbsent {
                    return nil
                }
                return device
            },
            deviceState: { _ in "Booted" },
            ioClient: { [self] _ in ioClient },
            framebufferDescriptors: { [self] _ in
                if failure == .selectorChanged {
                    throw Self.capability("Injected changed framebuffer descriptor selector.")
                }
                return descriptors
            },
            framebufferSurface: { [self] descriptor in
                guard descriptors.contains(where: { $0 === descriptor }) else { return nil }
                guard failure != .surfaceAbsent else { return nil }
                if surfaceRequiresRegistration,
                   activeRegistrations.withLock({ $0 }) == 0
                {
                    return nil
                }
                return surface
            },
            registerCallbacks: { [self] descriptor, _, frameChanged, _ in
                activeRegistrations.withLock { $0 += 1 }
                let identifier = String(describing: ObjectIdentifier(descriptor))
                frameCallbacks.withLock { $0[identifier] = frameChanged }
                if invokeFrameSynchronouslyOnRegister {
                    registeringCallbacks.withLock { $0 = true }
                    frameChanged()
                    registeringCallbacks.withLock { $0 = false }
                }
                return SimulatorKitFramebufferCallbackRegistration(
                    screenUUID: NSUUID(),
                    damageUUID: NSUUID()
                )
            },
            unregisterCallbacks: { [self] descriptor, _ in
                unregistrations.withLock { $0 += 1 }
                activeRegistrations.withLock { $0 -= 1 }
                let identifier = String(describing: ObjectIdentifier(descriptor))
                frameCallbacks.withLock { $0[identifier] = nil }
            }
        )
    }

    private static func capability(_ message: String) -> TrailError {
        TrailError(code: .capabilityUnavailable, message: message)
    }
}
