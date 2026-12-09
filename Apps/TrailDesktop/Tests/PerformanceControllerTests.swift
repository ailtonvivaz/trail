import Foundation
import Testing
@testable import TrailDesktop

@Suite("Performance controller", .serialized)
@MainActor
struct PerformanceControllerTests {
    @Test("History is bounded, preserves gaps and starts a new process epoch")
    func boundedHistoryAndEpochs() {
        var history = DesktopPerformanceHistory(capacity: 180)
        for index in 0..<181 {
            history.append(sample(
                capturedAt: Date(timeIntervalSince1970: Double(index)),
                processID: 7,
                cpu: index == 90 ? nil : Double(index),
                memory: UInt64(index + 1)
            ))
        }

        #expect(history.points.count == 180)
        #expect(history.points.first?.capturedAt == Date(timeIntervalSince1970: 1))
        let cpuSeries = history.chartPoints(for: .cpu)
        #expect(Set(cpuSeries.map(\.segment)).count == 2)
        #expect(!cpuSeries.contains { $0.value == 0 && $0.capturedAt == Date(timeIntervalSince1970: 90) })

        let result = history.append(sample(
            capturedAt: Date(timeIntervalSince1970: 182),
            processID: 8,
            cpu: 250,
            memory: nil
        ))
        #expect(result == .resetAndInserted)
        #expect(history.points.count == 1)
        #expect(history.epoch?.processID == 8)
        #expect(history.statistics(for: .cpu).maximum == 250)
        #expect(history.statistics(for: .memory).maximum == nil)
    }

    @Test("Memory reads as its byte count, not the UInt64's bit pattern")
    func memoryValueIsByteCount() {
        var history = DesktopPerformanceHistory(capacity: 4)
        history.append(sample(
            capturedAt: Date(timeIntervalSince1970: 1),
            processID: 7,
            cpu: 1,
            memory: 32_980_992
        ))

        #expect(history.points.last?.value(for: .memory) == 32_980_992)
        #expect(history.statistics(for: .memory).maximum == 32_980_992)
    }

    @Test("Rich observations remain live and preserve gaps as gaps")
    func richObservationsRemainTyped() async throws {
        let details = DesktopPerformanceDetails(
            frames: DesktopPerformanceFrameMetrics(
                jankPercent: 12,
                droppedFrameCount: 3,
                totalFrameCount: 120,
                p50Milliseconds: 8,
                p90Milliseconds: 14,
                p95Milliseconds: 18,
                p99Milliseconds: 32,
                frameDeadlineMilliseconds: nil,
                refreshRateHz: 60
            )
        )
        let service = PerformanceServiceStub()
        let controller = makeController(service: service)

        await controller.activate(applicationID: "app.example")
        try await waitForObservationCount(1, service: service)
        await service.send(.value(.success(sample(
            applicationID: "app.example",
            processID: 7,
            cpu: nil,
            memory: nil,
            details: details
        ))))
        try await waitForState(controller) { $0 == .live }

        #expect(controller.history.points.first?.details.frames?.jankPercent == 12)
        #expect(controller.history.chartPoints(for: .jank).map(\.value) == [12])
        #expect(controller.history.chartPoints(for: .diskReadRate).isEmpty)
        await controller.stop()
    }

    @Test("A missing application never reaches the service")
    func requiresApplicationWithoutSampling() async {
        let service = PerformanceServiceStub()
        let controller = makeController(service: service)

        await controller.activate(applicationID: "   ")

        #expect(controller.presentationState == .requiresApplication)
        #expect(await service.observationCount() == 0)
        #expect(await service.capabilityCount() == 0)
        await controller.stop()
    }

    @Test("One subscription per target: every sample of the stream lands in the history")
    func samplesFollowTheObservation() async throws {
        let service = PerformanceServiceStub()
        let controller = makeController(service: service)

        await controller.activate(applicationID: "app.example")
        try await waitForObservationCount(1, service: service)
        #expect(controller.presentationState == .loading)

        await service.send(.value(.success(sample(
            capturedAt: Date(timeIntervalSince1970: 1),
            processID: 7,
            cpu: 1,
            memory: 1_024
        ))))
        await service.send(.value(.success(sample(
            capturedAt: Date(timeIntervalSince1970: 2),
            processID: 7,
            cpu: 2,
            memory: 2_048
        ))))
        try await waitForPointCount(2, controller: controller)

        #expect(controller.presentationState == .live)
        #expect(await service.observationCount() == 1)
        await controller.stop()
    }

    @Test("Pause ends the subscription, resume subscribes again and clear is local")
    func pauseResumeClearAndStop() async throws {
        let service = PerformanceServiceStub()
        let controller = makeController(service: service)

        await controller.activate(applicationID: "app.example")
        try await waitForObservationCount(1, service: service)
        await service.send(.value(.success(sample(processID: 7, cpu: 1, memory: 1_024))))
        try await waitForState(controller) { $0 == .live }

        await controller.togglePause()
        #expect(controller.presentationState == .paused)
        try await waitForTerminationCount(1, service: service)

        await controller.togglePause()
        try await waitForObservationCount(2, service: service)
        controller.clear()
        #expect(controller.history.points.isEmpty)

        await controller.stop()
        #expect(controller.presentationState == .idle)
        try await waitForTerminationCount(2, service: service)
        #expect(await service.observationCount() == 2)
    }

    @Test("A failed reading or a lost connection retries in place and the next sample recovers")
    func failedReadingsRecoverOnTheSameStream() async throws {
        let service = PerformanceServiceStub()
        let controller = makeController(service: service)

        await controller.activate(applicationID: "app.example")
        try await waitForObservationCount(1, service: service)

        await service.send(.value(.failure(RetryableFixtureError())))
        try await waitForState(controller) {
            if case .retrying(attempt: 1, _) = $0 { true } else { false }
        }

        await service.send(.value(.success(sample(processID: 9, cpu: 12, memory: 2_048))))
        try await waitForState(controller) { $0 == .live }
        #expect(controller.history.points.count == 1)

        await service.send(.stale(PresentationError.map(RetryableFixtureError())))
        try await waitForState(controller) {
            if case .retrying(attempt: 1, _) = $0 { true } else { false }
        }
        await service.send(.current)
        try await waitForState(controller) { $0 == .live }
        #expect(controller.history.points.count == 1)
        #expect(await service.observationCount() == 1)
        await controller.stop()
    }

    @Test("Replacing a target ends the old subscription")
    func targetReplacementDiscardsOldWork() async throws {
        let service = PerformanceServiceStub()
        let controller = makeController(service: service)

        await controller.activate(applicationID: "first.app")
        try await waitForObservationCount(1, service: service)
        await controller.activate(applicationID: "second.app")
        try await waitForObservationCount(2, service: service)
        try await waitForTerminationCount(1, service: service)

        await service.send(
            .value(.success(sample(applicationID: "first.app", processID: 3, cpu: 1, memory: 1))),
            to: "first.app"
        )
        await service.send(
            .value(.success(sample(applicationID: "second.app", processID: 17, cpu: 5, memory: 8_192))),
            to: "second.app"
        )
        try await waitForState(controller) { $0 == .live }

        #expect(controller.applicationID == "second.app")
        #expect(controller.history.epoch?.applicationID == "second.app")
        #expect(controller.history.points.count == 1)
        await controller.stop()
    }

    @Test("An unavailable capability never subscribes")
    func unavailableCapabilityStopsBeforeSampling() async throws {
        let unavailable = DesktopPerformanceCapability(sample: DesktopToolOperationAvailability(
            status: .unavailable,
            diagnostic: DesktopToolDiagnostic(code: "not_supported", message: "Unavailable")
        ))
        let service = PerformanceServiceStub(capability: unavailable)
        let controller = makeController(service: service)

        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) {
            if case .unavailable = $0 { true } else { false }
        }

        #expect(await service.observationCount() == 0)
        await controller.stop()
    }

    private func makeController(service: PerformanceServiceStub) -> PerformanceController {
        PerformanceController(deviceID: "device", service: service)
    }

    private func waitForObservationCount(
        _ count: Int,
        service: PerformanceServiceStub
    ) async throws {
        for _ in 0..<1_000 {
            if await service.observationCount() >= count { return }
            await Task.yield()
        }
        throw TestTimeout()
    }

    private func waitForTerminationCount(
        _ count: Int,
        service: PerformanceServiceStub
    ) async throws {
        for _ in 0..<1_000 {
            if await service.terminationCount() >= count { return }
            await Task.yield()
        }
        throw TestTimeout()
    }

    private func waitForPointCount(
        _ count: Int,
        controller: PerformanceController
    ) async throws {
        for _ in 0..<1_000 {
            if controller.history.points.count >= count { return }
            await Task.yield()
        }
        throw TestTimeout()
    }

    private func waitForState(
        _ controller: PerformanceController,
        predicate: (PerformancePresentationState) -> Bool
    ) async throws {
        for _ in 0..<1_000 {
            if predicate(controller.presentationState) { return }
            await Task.yield()
        }
        throw TestTimeout()
    }
}

private actor PerformanceServiceStub: DesktopPerformanceServicing {
    typealias Element = DesktopObserved<Result<DesktopPerformanceSample, any Error>>

    private let capability: DesktopPerformanceCapability
    private var capabilityCalls = 0
    private var observations: [String: AsyncThrowingStream<Element, any Error>.Continuation] = [:]
    private var observationCalls = 0
    private var terminations = 0

    init(
        capability: DesktopPerformanceCapability = DesktopPerformanceCapability(
            sample: DesktopToolOperationAvailability(status: .ready, diagnostic: nil)
        )
    ) {
        self.capability = capability
    }

    func performanceCapability(deviceID _: String) async throws -> DesktopPerformanceCapability {
        capabilityCalls += 1
        return capability
    }

    func samplePerformance(
        deviceID _: String,
        applicationID _: String
    ) async throws -> DesktopPerformanceSample {
        Issue.record("The controller follows the observation; it never samples on its own")
        throw CancellationError()
    }

    func observePerformance(
        deviceID _: String,
        applicationID: String
    ) async -> AsyncThrowingStream<Element, any Error> {
        observationCalls += 1
        let (stream, continuation) = AsyncThrowingStream<Element, any Error>.makeStream()
        continuation.onTermination = { _ in
            Task { await self.recordTermination() }
        }
        observations[applicationID] = continuation
        return stream
    }

    func send(_ element: Element, to applicationID: String = "app.example") {
        observations[applicationID]?.yield(element)
    }

    func capabilityCount() -> Int { capabilityCalls }
    func observationCount() -> Int { observationCalls }
    func terminationCount() -> Int { terminations }

    private func recordTermination() { terminations += 1 }
}

private struct RetryableFixtureError: Error {}
private struct TestTimeout: Error {}

private func sample(
    capturedAt: Date = Date(timeIntervalSince1970: 1),
    applicationID: String = "app.example",
    processID: Int?,
    cpu: Double?,
    memory: UInt64?,
    details: DesktopPerformanceDetails = DesktopPerformanceDetails()
) -> DesktopPerformanceSample {
    DesktopPerformanceSample(
        deviceID: "device",
        sessionID: "session",
        generation: 1,
        capturedAt: capturedAt,
        applicationID: applicationID,
        selectedProcessID: processID,
        targetSource: processID == nil ? .unresolved : .application,
        cpuPercent: cpu,
        residentMemoryBytes: memory,
        details: details,
        diagnosticNote: nil,
        correlationID: "correlation"
    )
}
