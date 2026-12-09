import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Biometrics controller")
struct BiometricsControllerTests {
    @MainActor
    @Test("Typed unavailable capability terminates without calling an operation")
    func unavailableCapabilityDoesNotCallOperations() async {
        let service = BiometricsServiceSpy(capability: unavailableCapability())
        let controller = makeController(service: service)

        await controller.setDemand(.enrollmentUI, active: true)

        #expect(await eventuallyBiometrics {
            if case .unavailable = controller.presentationState { true } else { false }
        })
        let snapshot = await service.snapshot()
        #expect(snapshot.capabilityCalls == 1)
        #expect(snapshot.enrollmentCalls == 0)
        #expect(snapshot.detectCalls == 0)
        #expect(snapshot.setRequests.isEmpty)
        #expect(snapshot.responses.isEmpty)
        await controller.stop()
    }

    @MainActor
    @Test("Prompt monitoring follows one observation whose reads never overlap")
    func promptMonitoringIsSequential() async {
        let service = BiometricsServiceSpy(
            capability: readyCapability(),
            detectionDelay: .milliseconds(20)
        )
        let controller = makeController(service: service)

        await controller.setDemand(.enrollmentUI, active: true)

        #expect(await eventuallyBiometrics { await service.snapshot().detectCalls >= 3 })
        #expect(controller.presentationState == .ready)
        #expect(controller.prompt?.active == true)
        #expect(await service.snapshot().maximumConcurrentDetections == 1)
        await controller.stop()
        #expect(controller.presentationState == .inactive)
        // The fake daemon's poll ends with the subscription, right after the monitor.
        #expect(await eventuallyBiometrics { await service.snapshot().activeDetections == 0 })
    }

    @MainActor
    @Test("A replaced Session (session_stale) does not end prompt monitoring")
    func sessionStaleKeepsMonitoring() async {
        let service = BiometricsServiceSpy(capability: readyCapability())
        await service.failNextDetections(2, with: TrailClientError(
            code: .sessionStale,
            message: "The Session lease no longer belongs to the active generation."
        ))
        let controller = makeController(service: service)

        await controller.setDemand(.promptNotice, active: true)

        #expect(await eventuallyBiometrics { await service.snapshot().detectCalls >= 4 })
        #expect(controller.prompt?.active == true)
        await controller.stop()
    }

    @MainActor
    @Test("Enrollment mutation publishes only a confirmed current-epoch response")
    func enrollmentMutationRejectsStaleResponse() async {
        let gate = BiometricsGate()
        let service = BiometricsServiceSpy(capability: enrollmentOnlyCapability())
        await service.blockSet(with: gate)
        let controller = makeController(service: service)

        await controller.setDemand(.enrollmentUI, active: true)
        #expect(await eventuallyBiometrics { controller.presentationState == .ready })
        controller.setEnrollment(true)
        #expect(await eventuallyBiometrics { await service.snapshot().setRequests == [true] })
        #expect(controller.mutation == .enrollment(true))

        let release = Task { await controller.setDemand(.enrollmentUI, active: false) }
        await gate.open()
        await release.value

        #expect(controller.presentationState == .inactive)
        #expect(controller.enrollment == nil)
        #expect(controller.mutation == nil)
    }

    @MainActor
    @Test("Enrollment changed outside Trail shows while the tab is open")
    func enrollmentIsReReadWhileMonitoring() async {
        let service = BiometricsServiceSpy(capability: readyCapability())
        let controller = makeController(service: service)

        await controller.setDemand(.enrollmentUI, active: true)
        #expect(await eventuallyBiometrics { controller.enrollment?.enrolled == false })

        // Enrolled outside Trail: the daemon pushes it, nothing re-reads on a timer.
        await service.setDeviceEnrolled(true)
        #expect(await eventuallyBiometrics { controller.enrollment?.enrolled == true })
        await controller.stop()
    }

    @MainActor
    @Test("After Trail's own enrollment write, pushed readings follow the device again")
    func enrollmentFollowResumesAfterMutation() async {
        let service = BiometricsServiceSpy(capability: readyCapability())
        let controller = makeController(service: service)

        await controller.setDemand(.enrollmentUI, active: true)
        #expect(await eventuallyBiometrics { controller.enrollment?.enrolled == false })
        controller.setEnrollment(true)
        #expect(await eventuallyBiometrics { controller.enrollment?.enrolled == true && controller.mutation == nil })
        // The device changes again outside Trail once the write landed: the push wins.
        await service.setDeviceEnrolled(false)
        #expect(await eventuallyBiometrics { controller.enrollment?.enrolled == false })
        await controller.stop()
    }

    @MainActor
    @Test("An enrollment failure stays visible while the prompt monitor keeps ticking")
    func mutationErrorSurvivesMonitorTicks() async {
        let service = BiometricsServiceSpy(capability: readyCapability())
        await service.failSet()
        let controller = makeController(service: service)

        await controller.setDemand(.enrollmentUI, active: true)
        #expect(await eventuallyBiometrics { controller.presentationState == .ready })
        controller.setEnrollment(true)
        #expect(await eventuallyBiometrics { controller.presentedError != nil && controller.mutation == nil })
        let detectsAtFailure = await service.snapshot().detectCalls
        #expect(await eventuallyBiometrics { await service.snapshot().detectCalls >= detectsAtFailure + 3 })
        #expect(controller.presentedError != nil)

        controller.presentedError = nil
        #expect(controller.presentedError == nil)
        await controller.stop()
    }

    @MainActor
    @Test("Match and non-match availability remain independent")
    func responseAvailabilityIsIndependent() async {
        let service = BiometricsServiceSpy(capability: responseSplitCapability())
        let controller = makeController(service: service)

        await controller.setDemand(.enrollmentUI, active: true)
        #expect(await eventuallyBiometrics { controller.presentationState == .ready })

        controller.respond(.nonMatch)
        #expect(controller.presentedError?.kind == .capability)
        #expect(controller.presentedError?.technicalCode == "non_match_unavailable")
        #expect(await service.snapshot().responses.isEmpty)

        controller.presentedError = nil
        controller.respond(.match)
        #expect(await eventuallyBiometrics { controller.lastResponse?.outcome == .match })
        #expect(await service.snapshot().responses == [.match])
        await controller.stop()
    }

    @MainActor
    @Test("Enrolling through the device's Settings asks first and reports itself while it runs")
    func enrollmentDrivingDeviceUIAsksFirst() async {
        let gate = BiometricsGate()
        let service = BiometricsServiceSpy(capability: enrollmentOnlyCapability())
        await service.blockSet(with: gate)
        let controller = makeController(service: service, enrollmentDrivesDeviceUI: true)
        await controller.setDemand(.enrollmentUI, active: true)
        #expect(await eventuallyBiometrics { controller.presentationState == .ready })

        controller.requestEnrollment(true)
        #expect(controller.enrollmentConfirmationRequested)
        #expect(controller.mutation == nil)
        controller.cancelEnrollmentConfirmation()
        #expect(!controller.enrollmentConfirmationRequested)
        #expect(await service.snapshot().setRequests.isEmpty)

        controller.requestEnrollment(true)
        controller.confirmEnrollment()
        #expect(!controller.enrollmentConfirmationRequested)
        #expect(controller.isEnrollingOnDevice)
        #expect(await eventuallyBiometrics { await service.snapshot().setRequests == [true] })
        await gate.open()
        #expect(await eventuallyBiometrics { controller.mutation == nil })
        #expect(!controller.isEnrollingOnDevice)
        await controller.stop()
    }

    @MainActor
    @Test("Enrollment that is a flag flip, and any removal, needs no confirmation")
    func enrollmentWithoutDeviceUIRunsDirectly() async {
        let service = BiometricsServiceSpy(capability: enrollmentOnlyCapability())
        let controller = makeController(service: service)
        await controller.setDemand(.enrollmentUI, active: true)
        #expect(await eventuallyBiometrics { controller.presentationState == .ready })

        controller.requestEnrollment(true)
        #expect(!controller.enrollmentConfirmationRequested)
        #expect(!controller.isEnrollingOnDevice)
        #expect(await eventuallyBiometrics { await service.snapshot().setRequests == [true] && controller.mutation == nil })
        await controller.stop()

        let androidService = BiometricsServiceSpy(capability: enrollmentOnlyCapability())
        let android = makeController(service: androidService, enrollmentDrivesDeviceUI: true)
        await android.setDemand(.enrollmentUI, active: true)
        #expect(await eventuallyBiometrics { android.presentationState == .ready })
        android.requestEnrollment(false)
        #expect(!android.enrollmentConfirmationRequested)
        #expect(await eventuallyBiometrics { await androidService.snapshot().setRequests == [false] })
        await android.stop()
    }

    @MainActor
    @Test("The tab comes and goes on a running monitor without restarting it; enrollment is pushed")
    func enrollmentUIOnRunningMonitor() async {
        let service = BiometricsServiceSpy(capability: readyCapability())
        let controller = makeController(service: service)

        await controller.setDemand(.promptNotice, active: true)
        #expect(await eventuallyBiometrics { controller.enrollment?.enrolled == false })
        // One subscription, one read: no re-read without a change.
        #expect(await service.snapshot().enrollmentCalls == 1)

        let epoch = controller.epoch
        await controller.setDemand(.enrollmentUI, active: true)
        await service.setDeviceEnrolled(true)
        #expect(await eventuallyBiometrics { controller.enrollment?.enrolled == true })
        #expect(controller.epoch == epoch)

        // The tab leaves: the monitor keeps running for the notice.
        await controller.setDemand(.enrollmentUI, active: false)
        #expect(controller.isMonitoring)
        #expect(controller.epoch == epoch)

        // The notice leaves too: monitoring stops and the state clears.
        await controller.setDemand(.promptNotice, active: false)
        #expect(controller.isMonitoring == false)
        #expect(controller.presentationState == .inactive)
        #expect(controller.epoch == nil)
    }

    @MainActor
    @Test("A demand that returns while the monitor stops keeps the newer monitor")
    func demandReturningDuringStopKeepsNewMonitor() async {
        let service = BiometricsServiceSpy(capability: readyCapability())
        let controller = makeController(service: service)

        await controller.setDemand(.enrollmentUI, active: true)
        #expect(await eventuallyBiometrics { controller.presentationState == .ready })
        // Tab switch: the old `.task` releases while the new one holds, interleaved on the main actor.
        let release = Task { await controller.setDemand(.enrollmentUI, active: false) }
        let hold = Task { await controller.setDemand(.promptNotice, active: true) }
        await release.value
        await hold.value
        #expect(controller.epoch != nil)
        #expect(await eventuallyBiometrics { controller.presentationState == .ready })
        let detects = await service.snapshot().detectCalls
        #expect(await eventuallyBiometrics { await service.snapshot().detectCalls > detects })
        await controller.stop()
        #expect(controller.isMonitoring == false)
    }

    @MainActor
    @Test("Releasing the demand ends the epoch and late prompt responses cannot overwrite it")
    func releaseRejectsLatePrompt() async {
        let gate = BiometricsGate()
        let service = BiometricsServiceSpy(capability: detectOnlyCapability())
        await service.blockNextDetection(with: gate)
        let controller = makeController(service: service)

        await controller.setDemand(.enrollmentUI, active: true)
        #expect(await eventuallyBiometrics { await service.snapshot().detectCalls == 1 })
        let firstEpoch = controller.epoch

        let release = Task { await controller.setDemand(.enrollmentUI, active: false) }
        await gate.open()
        await release.value

        #expect(firstEpoch != nil)
        #expect(controller.epoch == nil)
        #expect(controller.prompt == nil)
        #expect(controller.presentationState == .inactive)
    }
}

private actor BiometricsGate {
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = continuations
        continuations.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor BiometricsServiceSpy: DesktopBiometricsServicing {
    struct Snapshot: Sendable {
        let capabilityCalls: Int
        let enrollmentCalls: Int
        let detectCalls: Int
        let activeDetections: Int
        let maximumConcurrentDetections: Int
        let setRequests: [Bool]
        let responses: [DesktopBiometricMatchOutcome]
    }

    private let configuredCapability: DesktopBiometricsCapability
    private let detectionDelay: Duration
    private var setGate: BiometricsGate?
    private var detectionGate: BiometricsGate?
    private var capabilityCalls = 0
    private var enrollmentCalls = 0
    private var detectCalls = 0
    private var activeDetections = 0
    private var maximumConcurrentDetections = 0
    private var setRequests: [Bool] = []
    private var responses: [DesktopBiometricMatchOutcome] = []
    private var deviceEnrolled = false
    private var setFails = false

    init(
        capability: DesktopBiometricsCapability,
        detectionDelay: Duration = .zero
    ) {
        configuredCapability = capability
        self.detectionDelay = detectionDelay
    }

    func failSet() {
        setFails = true
    }

    /// The device changes outside Trail: the fake daemon pushes the new reading.
    func setDeviceEnrolled(_ enrolled: Bool) {
        deviceEnrolled = enrolled
        pushEnrollment()
    }

    private var enrollmentObservers: [UInt64: AsyncThrowingStream<DesktopObserved<DesktopBiometricEnrollmentReading>, any Error>.Continuation] = [:]
    private var nextObserverID: UInt64 = 0

    /// The daemon's `biometricEnrollment` topic: one read when subscribed, then a reading only when
    /// the enrollment changes (the fake's `setDeviceEnrolled`).
    nonisolated func observeBiometricEnrollment(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopBiometricEnrollmentReading>, any Error> {
        let (stream, continuation) = AsyncThrowingStream<DesktopObserved<DesktopBiometricEnrollmentReading>, any Error>.makeStream()
        await addEnrollmentObserver(continuation, deviceID: deviceID)
        return stream
    }

    private func addEnrollmentObserver(
        _ continuation: AsyncThrowingStream<DesktopObserved<DesktopBiometricEnrollmentReading>, any Error>.Continuation,
        deviceID: String
    ) async {
        nextObserverID &+= 1
        let id = nextObserverID
        enrollmentObservers[id] = continuation
        continuation.onTermination = { _ in Task { await self.removeEnrollmentObserver(id) } }
        let reading: DesktopBiometricEnrollmentReading
        do {
            reading = .success(try await biometricEnrollment(deviceID: deviceID))
        } catch {
            reading = .failure(error)
        }
        continuation.yield(.value(reading))
    }

    private func removeEnrollmentObserver(_ id: UInt64) {
        enrollmentObservers[id] = nil
    }

    private func pushEnrollment() {
        for continuation in enrollmentObservers.values {
            enrollmentCalls += 1
            continuation.yield(.value(.success(enrollment(deviceID: "ios:one", enrolled: deviceEnrolled, generation: 1))))
        }
    }

    func blockSet(with gate: BiometricsGate) {
        setGate = gate
    }

    func blockNextDetection(with gate: BiometricsGate) {
        detectionGate = gate
    }

    private var failingDetections: (count: Int, error: any Error)?

    func failNextDetections(_ count: Int, with error: any Error) {
        failingDetections = (count, error)
    }

    func biometricsCapability(deviceID _: String) async throws -> DesktopBiometricsCapability {
        capabilityCalls += 1
        return configuredCapability
    }

    /// The daemon's `biometricPrompt` topic: one read loop while subscribed, every reading pushed
    /// (the fake does not coalesce unchanged ones, so tests can count reads).
    nonisolated func observeBiometricPrompt(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopBiometricPromptReading>, any Error> {
        AsyncThrowingStream { continuation in
            let poll = Task {
                while !Task.isCancelled {
                    let reading: DesktopBiometricPromptReading
                    do {
                        reading = .success(try await self.detectBiometricPrompt(deviceID: deviceID))
                    } catch is CancellationError {
                        // The subscription ended mid-read.
                        break
                    } catch {
                        reading = .failure(error)
                    }
                    continuation.yield(.value(reading))
                    do {
                        try await ContinuousClock().sleep(for: .milliseconds(5))
                    } catch {
                        // The subscription ended between reads.
                        break
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in poll.cancel() }
        }
    }

    func detectBiometricPrompt(deviceID: String) async throws -> DesktopBiometricPromptSnapshot {
        detectCalls += 1
        activeDetections += 1
        maximumConcurrentDetections = max(maximumConcurrentDetections, activeDetections)
        defer { activeDetections -= 1 }
        if let detectionGate {
            self.detectionGate = nil
            await detectionGate.wait()
        }
        if detectionDelay > .zero {
            try await ContinuousClock().sleep(for: detectionDelay)
        }
        if let failing = failingDetections, failing.count > 0 {
            failingDetections = failing.count > 1 ? (failing.count - 1, failing.error) : nil
            throw failing.error
        }
        return prompt(deviceID: deviceID, generation: UInt64(detectCalls))
    }

    func biometricEnrollment(deviceID: String) async throws -> DesktopBiometricEnrollmentSnapshot {
        enrollmentCalls += 1
        return enrollment(deviceID: deviceID, enrolled: deviceEnrolled, generation: 1)
    }

    func setBiometricEnrollment(
        deviceID: String,
        enrolled: Bool
    ) async throws -> DesktopBiometricEnrollmentSnapshot {
        setRequests.append(enrolled)
        if let setGate { await setGate.wait() }
        if setFails { throw DesktopBiometricsServiceError.invalidResponse("set_failed") }
        return enrollment(deviceID: deviceID, enrolled: enrolled, generation: 2)
    }

    func respondToBiometricPrompt(
        deviceID: String,
        outcome: DesktopBiometricMatchOutcome
    ) async throws -> DesktopBiometricMatchReceipt {
        responses.append(outcome)
        return DesktopBiometricMatchReceipt(
            target: DesktopBiometricsTarget(deviceID: deviceID),
            sessionID: "session-1",
            generation: 1,
            outcome: outcome,
            correlationID: "response"
        )
    }

    func snapshot() -> Snapshot {
        Snapshot(
            capabilityCalls: capabilityCalls,
            enrollmentCalls: enrollmentCalls,
            detectCalls: detectCalls,
            activeDetections: activeDetections,
            maximumConcurrentDetections: maximumConcurrentDetections,
            setRequests: setRequests,
            responses: responses
        )
    }
}

@MainActor
private func makeController(
    service: BiometricsServiceSpy,
    enrollmentDrivesDeviceUI: Bool = false
) -> BiometricsController {
    BiometricsController(
        deviceID: "ios:one",
        service: service,
        enrollmentDrivesDeviceUI: enrollmentDrivesDeviceUI
    )
}

private func prompt(
    deviceID: String,
    generation: UInt64
) -> DesktopBiometricPromptSnapshot {
    DesktopBiometricPromptSnapshot(
        target: DesktopBiometricsTarget(deviceID: deviceID),
        sessionID: "session-1",
        generation: generation,
        active: true,
        modality: .face,
        anchor: DesktopBiometricAnchor(x: 0.25, y: 0.25, width: 0.5, height: 0.2),
        correlationID: "prompt"
    )
}

private func enrollment(
    deviceID: String,
    enrolled: Bool,
    generation: UInt64
) -> DesktopBiometricEnrollmentSnapshot {
    DesktopBiometricEnrollmentSnapshot(
        target: DesktopBiometricsTarget(deviceID: deviceID),
        sessionID: "session-1",
        generation: generation,
        enrolled: enrolled,
        sensor: .fingerprint,
        correlationID: "enrollment"
    )
}

private func readyCapability() -> DesktopBiometricsCapability {
    capability(
        detect: .ready,
        get: .ready,
        set: .ready,
        match: .ready,
        nonMatch: .ready
    )
}

private func unavailableCapability() -> DesktopBiometricsCapability {
    capability(
        detect: .unavailable,
        get: .unavailable,
        set: .unavailable,
        match: .unavailable,
        nonMatch: .unavailable,
        diagnosticCode: "android_biometrics_unavailable"
    )
}

private func enrollmentOnlyCapability() -> DesktopBiometricsCapability {
    capability(
        detect: .unavailable,
        get: .ready,
        set: .ready,
        match: .unavailable,
        nonMatch: .unavailable
    )
}

private func detectOnlyCapability() -> DesktopBiometricsCapability {
    capability(
        detect: .ready,
        get: .unavailable,
        set: .unavailable,
        match: .unavailable,
        nonMatch: .unavailable
    )
}

private func responseSplitCapability() -> DesktopBiometricsCapability {
    let base = capability(
        detect: .unavailable,
        get: .unavailable,
        set: .unavailable,
        match: .ready,
        nonMatch: .unavailable
    )
    return DesktopBiometricsCapability(
        detectPrompt: base.detectPrompt,
        getEnrollment: base.getEnrollment,
        setEnrollment: base.setEnrollment,
        match: base.match,
        nonMatch: DesktopBiometricsOperationAvailability(
            status: .unavailable,
            diagnostic: DesktopBiometricsDiagnostic(code: "non_match_unavailable")
        )
    )
}

private func capability(
    detect: DesktopBiometricsOperationStatus,
    get: DesktopBiometricsOperationStatus,
    set: DesktopBiometricsOperationStatus,
    match: DesktopBiometricsOperationStatus,
    nonMatch: DesktopBiometricsOperationStatus,
    diagnosticCode: String? = nil
) -> DesktopBiometricsCapability {
    func availability(_ status: DesktopBiometricsOperationStatus) -> DesktopBiometricsOperationAvailability {
        DesktopBiometricsOperationAvailability(
            status: status,
            diagnostic: diagnosticCode.map { DesktopBiometricsDiagnostic(code: $0) }
        )
    }
    return DesktopBiometricsCapability(
        detectPrompt: availability(detect),
        getEnrollment: availability(get),
        setEnrollment: availability(set),
        match: availability(match),
        nonMatch: availability(nonMatch)
    )
}

@MainActor
private func eventuallyBiometrics(
    timeout: Duration = .seconds(2),
    condition: @escaping @MainActor () async -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return true }
        await Task.yield()
    }
    return await condition()
}
