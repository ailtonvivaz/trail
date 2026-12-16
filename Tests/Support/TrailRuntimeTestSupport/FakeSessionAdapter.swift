import Synchronization
import TrailRuntime

public enum FakeSessionStage: String, Sendable, Hashable, CaseIterable {
    case discovery
    case resolve
    case start
    case stop
    case create
    case ping
    case screen
    case screenshot
    case perception
    case input
    case stream
    case visual
    case prepareShutdown
    case shutdown
    case shutdownComplete
    case recover
    case adapterShutdown
}

public struct FakeOutputFixture: Sendable {
    public let screen: ScreenGeometry
    public let screenshot: PlatformScreenshot
    public let perceptionByApplicationID: [String: PlatformPerceptionObservation]
    public let screenStreamSubscription: (any PlatformScreenStreamSubscription)?
    public let visualObservationSubscription: (any PlatformVisualObservationSubscription)?
    /// What records the fake's screen; nil is a device whose screen cannot be recorded.
    public let screenVideo: FakeScreenVideoDevice?

    public init(
        screen: ScreenGeometry,
        screenshot: PlatformScreenshot,
        perceptionByApplicationID: [String: PlatformPerceptionObservation],
        screenStreamSubscription: (any PlatformScreenStreamSubscription)? = nil,
        visualObservationSubscription: (any PlatformVisualObservationSubscription)? = nil,
        screenVideo: FakeScreenVideoDevice? = nil
    ) {
        self.screen = screen
        self.screenshot = screenshot
        self.perceptionByApplicationID = perceptionByApplicationID
        self.screenStreamSubscription = screenStreamSubscription
        self.visualObservationSubscription = visualObservationSubscription
        self.screenVideo = screenVideo
    }
}

public struct FakeInputFixture: Sendable {
    public var elementGrounding: ElementGrounding = .platform
    private let operation: @Sendable (PlatformInputAction) throws -> PlatformActionResult
    private let interactivePointerOperation: @Sendable (InteractivePointerEvent) throws -> Void
    /// The device's screen reader as the fake reports it (nil: no reader).
    public var screenReader: ScreenReaderState?
    /// Answers a request to close the keyboard (recorded as the input `keyboard:dismiss`). Nil: a
    /// device that cannot close it.
    public var dismissKeyboard: (@Sendable () -> Bool)?

    public init(result: PlatformActionResult) {
        operation = { _ in result }
        interactivePointerOperation = { _ in }
    }

    public init(
        operation: @escaping @Sendable (PlatformInputAction) throws -> PlatformActionResult,
        interactivePointerOperation: @escaping @Sendable (InteractivePointerEvent) throws -> Void = {
            _ in
        }
    ) {
        self.operation = operation
        self.interactivePointerOperation = interactivePointerOperation
    }

    func perform(_ action: PlatformInputAction) throws -> PlatformActionResult {
        try operation(action)
    }

    func performInteractivePointer(_ event: InteractivePointerEvent) throws {
        try interactivePointerOperation(event)
    }
}

/// A foldable device: reads return the current state; a change applies `change` to it.
public final class FakeFoldFixture: Sendable {
    private let current: Mutex<DeviceFoldState>
    private let driven = Mutex<[DeviceFoldDrive]>([])
    private let turned = Mutex<[DevicePhysicalOrientation]>([])
    private let lateArrival = Mutex<DeviceFoldState?>(nil)
    private let change: @Sendable (DeviceFoldChangeRequest, DeviceFoldState) throws -> DeviceFoldState

    public init(
        initial: DeviceFoldState,
        change: @escaping @Sendable (DeviceFoldChangeRequest, DeviceFoldState) throws
            -> DeviceFoldState
    ) {
        current = Mutex(initial)
        self.change = change
    }

    func state() -> DeviceFoldState {
        current.withLock { $0 }
    }

    /// Every continuous drive applied, in order.
    public var drives: [DeviceFoldDrive] {
        driven.withLock { $0 }
    }

    func drive(_ drive: DeviceFoldDrive) {
        driven.withLock { $0.append(drive) }
    }

    /// Every turn applied, in order.
    public var turns: [DevicePhysicalOrientation] {
        turned.withLock { $0 }
    }

    func turn(_ orientation: DevicePhysicalOrientation) {
        turned.withLock { $0.append(orientation) }
    }

    /// A state the device reaches only after a change gives up (its panel lights late): a change
    /// that throws leaves the device here, so the reads after the failure find it.
    public func lightsLate(_ state: DeviceFoldState) {
        lateArrival.withLock { $0 = state }
    }

    func apply(_ request: DeviceFoldChangeRequest) throws -> DeviceFoldState {
        do {
            return try current.withLock { state in
                state = try change(request, state)
                return state
            }
        } catch {
            if let late = lateArrival.withLock({ $0 }) {
                current.withLock { $0 = late }
            }
            throw error
        }
    }
}

public struct FakeRuntimeEvent: Sendable, Hashable {
    public let sequence: UInt64
    public let stage: FakeSessionStage
    public let deviceID: DeviceID?
    public let sessionID: String?
    public let detail: String
}

public struct FakeStageFault: Sendable, Hashable {
    public let error: TrailError
    public let resourceAbsenceProven: Bool

    public init(error: TrailError, resourceAbsenceProven: Bool = true) {
        self.error = error
        self.resourceAbsenceProven = resourceAbsenceProven
    }
}

/// Deterministic resources created by the fake adapter's transactional setup.
///
/// They model ownership and rollback order only. They are intentionally not future Trail
/// capabilities and never escape the test-support target.
public enum FakeSessionSetupResource: String, Sendable, Hashable, CaseIterable {
    case artifactReservation
    case runnerProcess
    case privateTransport
}

public enum FakeSessionSetupJournalAction: String, Sendable, Hashable {
    case started
    case rolledBack
}

public struct FakeSessionSetupJournalEntry: Sendable, Hashable {
    public let sequence: UInt64
    public let deviceID: DeviceID
    public let sessionID: String
    public let resource: FakeSessionSetupResource
    public let action: FakeSessionSetupJournalAction
}

/// Resources explicitly created and retained by `FakeSessionAdapter` and its barriers.
///
/// This is deliberately not a process-global resource inspection. The fake does not create or
/// own tasks, timers, child processes, or file descriptors, so those explicit ownership counts
/// are structurally zero while the adapter remains an in-memory test double.
public struct FakeAdapterResourceLedger: Sendable, Hashable {
    public let activeConnections: Int
    public let pendingBarrierContinuations: Int
    public let pendingBarrierObservers: Int
    public let ownedTasks: Int
    public let ownedTimers: Int
    public let ownedChildProcesses: Int
    public let ownedFileDescriptors: Int

    public var isEmpty: Bool {
        activeConnections == 0
            && pendingBarrierContinuations == 0
            && pendingBarrierObservers == 0
            && ownedTasks == 0
            && ownedTimers == 0
            && ownedChildProcesses == 0
            && ownedFileDescriptors == 0
    }

    init(
        activeConnections: Int,
        pendingBarrierContinuations: Int,
        pendingBarrierObservers: Int
    ) {
        self.activeConnections = activeConnections
        self.pendingBarrierContinuations = pendingBarrierContinuations
        self.pendingBarrierObservers = pendingBarrierObservers
        self.ownedTasks = 0
        self.ownedTimers = 0
        self.ownedChildProcesses = 0
        self.ownedFileDescriptors = 0
    }
}

private actor FakeAdapterState {
    var devices: [DeviceDescriptor]
    var outputFixture: FakeOutputFixture?
    var inputFixture: FakeInputFixture?
    /// Fixed at construction, so connection setup reads it without an actor hop.
    nonisolated let foldFixture: FakeFoldFixture?
    var perceptionSequences: [String: [PlatformPerceptionObservation]] = [:]
    var perceptionSequenceIndices: [String: Int] = [:]
    var events: [FakeRuntimeEvent] = []
    var faults: [FakeSessionStage: FakeStageFault] = [:]
    var setupFaults: [FakeSessionSetupResource: FakeStageFault] = [:]
    var barriers: [FakeSessionStage: FakeStageBarrier] = [:]
    var activeSessions: [String: GenerationToken] = [:]
    var setupTokens: [String: GenerationToken] = [:]
    var activeSetupResources: [String: [FakeSessionSetupResource]] = [:]
    var setupJournal: [FakeSessionSetupJournalEntry] = []
    var sequence: UInt64 = 0
    var teardownAbsenceProven = true
    var recoveryAbsenceProven = true
    var livePowerStates: [DeviceID: DeviceObservedState] = [:]
    var preferredRoutes: Set<DeviceID> = []
    var restartsInSession = false
    var inSessionRestarts: [String] = []
    var deletedDeviceIDs: [DeviceID] = []

    func recordDeletion(_ deviceID: DeviceID) { deletedDeviceIDs.append(deviceID) }

    func setRestartsInSession(_ value: Bool) { restartsInSession = value }

    /// A reboot inside the Session: the device gets a new boot, the Session keeps its generation.
    func restartInSession(token: GenerationToken) throws -> DeviceRestartResult {
        inSessionRestarts.append(token.sessionID)
        guard let index = devices.firstIndex(where: { $0.deviceID == token.deviceID }) else {
            throw TrailError(code: .deviceNotFound, message: "The fake device is gone.")
        }
        let current = devices[index]
        let rebooted = try DeviceDescriptor(
            deviceID: current.deviceID,
            platform: current.platform,
            environment: current.environment,
            name: current.name,
            runtime: current.runtime,
            observedState: .started,
            bootIdentity: "rebooted-\(inSessionRestarts.count)-\(current.deviceID.nativeIdentifier)",
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: current.observedMonotonicNanoseconds + 1
        )
        devices[index] = rebooted
        return DeviceRestartResult(device: rebooted, wasStopped: false)
    }

    init(
        devices: [DeviceDescriptor],
        outputFixture: FakeOutputFixture?,
        inputFixture: FakeInputFixture?,
        foldFixture: FakeFoldFixture?
    ) {
        self.devices = devices
        self.outputFixture = outputFixture
        self.inputFixture = inputFixture
        self.foldFixture = foldFixture
    }

    func barrier(for stage: FakeSessionStage) -> FakeStageBarrier {
        if let existing = barriers[stage] {
            return existing
        }
        let barrier = FakeStageBarrier()
        barriers[stage] = barrier
        return barrier
    }

    func record(
        _ stage: FakeSessionStage,
        deviceID: DeviceID? = nil,
        sessionID: String? = nil,
        detail: String = ""
    ) {
        sequence &+= 1
        events.append(
            FakeRuntimeEvent(
                sequence: sequence,
                stage: stage,
                deviceID: deviceID,
                sessionID: sessionID,
                detail: detail
            )
        )
    }
}

public final class FakeSessionAdapter: SessionAdapter, Sendable {
    public let adapterID: String
    public let namespace: DeviceNamespace
    private let state: FakeAdapterState

    public init(
        adapterID: String = "fake-ios-simulator",
        namespace: DeviceNamespace = .iOSSimulator,
        devices: [DeviceDescriptor] = [],
        outputFixture: FakeOutputFixture? = nil,
        inputFixture: FakeInputFixture? = nil,
        foldFixture: FakeFoldFixture? = nil
    ) {
        self.adapterID = adapterID
        self.namespace = namespace
        self.state = FakeAdapterState(
            devices: devices,
            outputFixture: outputFixture,
            inputFixture: inputFixture,
            foldFixture: foldFixture
        )
    }

    public func setDevices(_ devices: [DeviceDescriptor]) async {
        await state.setDevices(devices)
    }

    public func setOutputFixture(_ fixture: FakeOutputFixture?) async {
        await state.setOutputFixture(fixture)
    }

    public func setInputFixture(_ fixture: FakeInputFixture?) async {
        await state.setInputFixture(fixture)
    }

    public func setPerceptionSequence(
        _ observations: [PlatformPerceptionObservation],
        applicationID: String
    ) async {
        await state.setPerceptionSequence(observations, applicationID: applicationID)
    }

    public func setFault(_ fault: FakeStageFault?, at stage: FakeSessionStage) async {
        await state.setFault(fault, at: stage)
    }

    public func setSetupFault(
        _ fault: FakeStageFault?,
        at resource: FakeSessionSetupResource
    ) async {
        await state.setSetupFault(fault, at: resource)
    }

    /// What the power watch reads; `nil` (the default) is an adapter without a cheap read.
    public func setLivePowerState(_ value: DeviceObservedState?, of deviceID: DeviceID) async {
        await state.setLivePowerState(value, of: deviceID)
    }

    public func livePowerState(of deviceID: DeviceID) async -> DeviceObservedState? {
        await state.livePowerStates[deviceID]
    }

    /// Whether a better route than the live Session's is usable (default: none).
    public func setPreferredRouteAvailable(_ value: Bool, of deviceID: DeviceID) async {
        await state.setPreferredRoute(value, of: deviceID)
    }

    public func livePreferredRouteAvailable(of deviceID: DeviceID) async -> Bool {
        await state.preferredRoutes.contains(deviceID)
    }

    public func setTeardownAbsenceProven(_ value: Bool) async {
        await state.setTeardownAbsenceProven(value)
    }

    public func setRecoveryAbsenceProven(_ value: Bool) async {
        await state.setRecoveryAbsenceProven(value)
    }

    /// Sessions created from now on restart their device inside themselves
    /// (`DeviceRestartInSessionConnection`).
    public func setRestartsInSession(_ value: Bool) async {
        await state.setRestartsInSession(value)
    }

    /// The Sessions (by id) that restarted their device inside themselves, in order.
    public func inSessionRestarts() async -> [String] {
        await state.inSessionRestarts
    }

    public func barrier(for stage: FakeSessionStage) async -> FakeStageBarrier {
        await state.barrier(for: stage)
    }

    public func recordedEvents() async -> [FakeRuntimeEvent] {
        await state.events
    }

    public func recordedSetupJournal() async -> [FakeSessionSetupJournalEntry] {
        await state.setupJournal
    }

    public func activeSetupResourceCount(for deviceID: DeviceID? = nil) async -> Int {
        await state.activeSetupResourceCount(for: deviceID)
    }

    public func activeSessionCount() async -> Int {
        await state.activeSessions.count
    }

    public func resourceLedger() async -> FakeAdapterResourceLedger {
        let inputs = await state.resourceLedgerInputs()
        var pendingContinuations = 0
        var pendingObservers = 0
        for barrier in inputs.barriers {
            let counts = await barrier.pendingResourceCounts()
            pendingContinuations += counts.continuations
            pendingObservers += counts.observers
        }
        return FakeAdapterResourceLedger(
            activeConnections: inputs.activeConnections,
            pendingBarrierContinuations: pendingContinuations,
            pendingBarrierObservers: pendingObservers
        )
    }

    public func createCount() async -> Int {
        await state.events.filter { $0.stage == .create }.count
    }

    public func discoverDevices() async throws -> [DeviceDescriptor] {
        let barrier = await state.barrier(for: .discovery)
        await state.record(.discovery)
        await barrier.arriveAndWait()
        if let fault = await state.faults[.discovery] {
            throw fault.error
        }
        return await state.devices
    }

    public func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        let barrier = await state.barrier(for: .resolve)
        await state.record(.resolve, deviceID: deviceID)
        await barrier.arriveAndWait()
        if let fault = await state.faults[.resolve] {
            throw fault.error
        }
        guard let device = await state.devices.first(where: { $0.deviceID == deviceID }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The fake device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return device
    }

    public func startDevice(_ deviceID: DeviceID) async throws -> DeviceStartResult {
        let barrier = await state.barrier(for: .start)
        await state.record(.start, deviceID: deviceID)
        await barrier.arriveAndWait()
        if let fault = await state.faults[.start] {
            throw fault.error
        }
        let devices = await state.devices
        guard let device = devices.first(where: { $0.deviceID == deviceID }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The fake device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        if device.observedState == .started {
            return DeviceStartResult(device: device, alreadyStarted: true)
        }
        let started = try DeviceDescriptor(
            deviceID: device.deviceID,
            platform: device.platform,
            environment: device.environment,
            name: device.name,
            runtime: device.runtime,
            observedState: .started,
            bootIdentity: "started-\(deviceID.nativeIdentifier)",
            sessionReadiness: .ready,
            diagnostic: device.diagnostic,
            observedMonotonicNanoseconds: device.observedMonotonicNanoseconds
        )
        await state.setDevices(devices.map { $0.deviceID == deviceID ? started : $0 })
        return DeviceStartResult(device: started, alreadyStarted: false)
    }

    public func stopDevice(_ deviceID: DeviceID) async throws -> DeviceStopResult {
        let barrier = await state.barrier(for: .stop)
        await state.record(.stop, deviceID: deviceID)
        await barrier.arriveAndWait()
        if let fault = await state.faults[.stop] {
            throw fault.error
        }
        let devices = await state.devices
        guard let device = devices.first(where: { $0.deviceID == deviceID }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The fake device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        if device.observedState == .stopped {
            return DeviceStopResult(device: device, alreadyStopped: true)
        }
        let stopped = try DeviceDescriptor(
            deviceID: device.deviceID,
            platform: device.platform,
            environment: device.environment,
            name: device.name,
            runtime: device.runtime,
            observedState: .stopped,
            bootIdentity: nil,
            sessionReadiness: .notProbed,
            diagnostic: device.diagnostic,
            observedMonotonicNanoseconds: device.observedMonotonicNanoseconds
        )
        await state.setDevices(devices.map { $0.deviceID == deviceID ? stopped : $0 })
        return DeviceStopResult(device: stopped, alreadyStopped: false)
    }

    /// The device leaves the fake host: it is no longer discovered. It must be stopped first.
    public func deleteDevice(_ deviceID: DeviceID) async throws -> DeviceDeleteResult {
        let devices = await state.devices
        guard let device = devices.first(where: { $0.deviceID == deviceID }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The fake device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard device.observedState == .stopped else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The fake device must be stopped before it is deleted.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        await state.setDevices(devices.filter { $0.deviceID != deviceID })
        await state.recordDeletion(deviceID)
        return DeviceDeleteResult(deviceID: deviceID, wasRunning: false)
    }

    /// The devices `deleteDevice` removed, in order.
    public func deletedDevices() async -> [DeviceID] {
        await state.deletedDeviceIDs
    }

    public func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        let barrier = await state.barrier(for: .create)
        await state.record(.create, deviceID: device.deviceID, sessionID: token.sessionID)
        await barrier.arriveAndWait()
        if let fault = await state.faults[.create] {
            throw SessionSetupFailure(
                error: fault.error,
                resourceAbsenceProven: fault.resourceAbsenceProven
            )
        }
        if let fault = await state.performTransactionalSetup(for: token) {
            throw SessionSetupFailure(
                error: fault.error,
                resourceAbsenceProven: fault.resourceAbsenceProven
            )
        }
        let inserted = await state.activate(token)
        guard inserted else {
            await state.rollbackSetup(for: token, absenceProven: false)
            throw SessionSetupFailure(
                error: TrailError(
                    code: .runnerUnavailable,
                    message: "The fake detected a duplicate active Session generation."
                ),
                resourceAbsenceProven: false
            )
        }
        let lifecycle = FakeConnectionLifecycle(token: token, state: state)
        let outputFixture = await state.outputFixture
        let inputFixture = await state.inputFixture
        if let outputFixture, let inputFixture {
            let connection = FakeOutputInputDeviceSessionConnection(
                lifecycle: lifecycle,
                token: token,
                state: state,
                outputFixture: outputFixture,
                inputFixture: inputFixture,
                foldFixture: state.foldFixture
            )
            guard let dismissKeyboard = inputFixture.dismissKeyboard else { return connection }
            return FakeKeyboardDeviceSessionConnection(base: connection, dismiss: dismissKeyboard)
        }
        if let foldFixture = state.foldFixture {
            return FakeFoldDeviceSessionConnection(lifecycle: lifecycle, fixture: foldFixture)
        }
        if let outputFixture {
            return FakeOutputDeviceSessionConnection(
                lifecycle: lifecycle,
                token: token,
                state: state,
                fixture: outputFixture
            )
        }
        if let inputFixture {
            return FakeInputDeviceSessionConnection(
                lifecycle: lifecycle,
                token: token,
                state: state,
                fixture: inputFixture
            )
        }
        if await state.restartsInSession {
            return FakeRestartingDeviceSessionConnection(lifecycle: lifecycle, token: token, state: state)
        }
        return FakeDeviceSessionConnection(lifecycle: lifecycle)
    }

    public func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        let barrier = await state.barrier(for: .recover)
        await state.record(.recover, deviceID: deviceID)
        await barrier.arriveAndWait()
        if let fault = await state.faults[.recover] {
            return SessionTeardownReport(
                resourceAbsenceProven: fault.resourceAbsenceProven,
                failures: [
                    CleanupFailure(
                        resource: deviceID.rawValue,
                        code: fault.error.code,
                        message: fault.error.message
                    ),
                ]
            )
        }
        let proven = await state.recoveryAbsenceProven
        if proven {
            await state.clearActiveSessions(for: deviceID)
            await state.clearSetupResources(for: deviceID)
            return SessionTeardownReport(resourceAbsenceProven: true)
        }
        // Like a physical adapter: a device out of reach says so.
        guard await state.livePowerStates[deviceID] == .unavailable else {
            return SessionTeardownReport(resourceAbsenceProven: false)
        }
        return SessionTeardownReport(
            resourceAbsenceProven: false,
            failures: [CleanupFailure(resource: adapterID, code: .deviceNotReady, message: "device out of reach")]
        )
    }

    public func shutdownAdapter() async -> [CleanupFailure] {
        let barrier = await state.barrier(for: .adapterShutdown)
        await state.record(.adapterShutdown)
        await barrier.arriveAndWait()
        if let fault = await state.faults[.adapterShutdown] {
            return [
                CleanupFailure(
                    resource: adapterID,
                    code: fault.error.code,
                    message: fault.error.message
                ),
            ]
        }
        return []
    }
}

private struct FakeFoldDeviceSessionConnection: DeviceFoldConnection, DeviceOrientationConnection {
    let lifecycle: FakeConnectionLifecycle
    let fixture: FakeFoldFixture

    func ping() async throws {
        try await lifecycle.ping()
    }

    func shutdown() async -> SessionTeardownReport {
        await lifecycle.shutdown()
    }

    func foldState() async throws -> DeviceFoldState {
        fixture.state()
    }

    func changeFold(_ request: DeviceFoldChangeRequest) async throws -> DeviceFoldState {
        try fixture.apply(request)
    }

    func driveFold(_ drive: DeviceFoldDrive) async throws {
        fixture.drive(drive)
    }

    func setDeviceOrientation(_ orientation: DevicePhysicalOrientation) async throws {
        fixture.turn(orientation)
    }
}

private struct FakeDeviceSessionConnection: RuntimeShutdownPreparingConnection {
    let lifecycle: FakeConnectionLifecycle

    func ping() async throws {
        try await lifecycle.ping()
    }

    func prepareForRuntimeShutdown() async {
        await lifecycle.prepareShutdown()
    }

    func shutdown() async -> SessionTeardownReport {
        await lifecycle.shutdown()
    }
}

private struct FakeRestartingDeviceSessionConnection: DeviceRestartInSessionConnection {
    let lifecycle: FakeConnectionLifecycle
    let token: GenerationToken
    let state: FakeAdapterState

    func ping() async throws {
        try await lifecycle.ping()
    }

    func shutdown() async -> SessionTeardownReport {
        await lifecycle.shutdown()
    }

    func restartInSession() async throws -> DeviceRestartResult {
        try await state.restartInSession(token: token)
    }
}

private struct FakeOutputDeviceSessionConnection: ScreenOutputConnection, ScreenVideoConnection,
    PerceptionOutputConnection, ScreenStreamOutputConnection, VisualOutputConnection
{
    let lifecycle: FakeConnectionLifecycle
    private let token: GenerationToken
    private let state: FakeAdapterState
    private let fixture: FakeOutputFixture

    init(
        lifecycle: FakeConnectionLifecycle,
        token: GenerationToken,
        state: FakeAdapterState,
        fixture: FakeOutputFixture
    ) {
        self.lifecycle = lifecycle
        self.token = token
        self.state = state
        self.fixture = fixture
    }

    func ping() async throws {
        try await lifecycle.ping()
    }

    func shutdown() async -> SessionTeardownReport {
        await lifecycle.shutdown()
    }

    func screenGeometry() async throws -> ScreenGeometry {
        let barrier = await state.barrier(for: .screen)
        await state.record(.screen, deviceID: token.deviceID, sessionID: token.sessionID)
        await barrier.arriveAndWait()
        if let fault = await state.faults[.screen] {
            throw fault.error
        }
        return fixture.screen
    }

    func captureScreenshot() async throws -> PlatformScreenshot {
        let barrier = await state.barrier(for: .screenshot)
        await state.record(.screenshot, deviceID: token.deviceID, sessionID: token.sessionID)
        await barrier.arriveAndWait()
        if let fault = await state.faults[.screenshot] {
            throw fault.error
        }
        return fixture.screenshot
    }

    func capturePerception(
        _ request: PerceptionRequest
    ) async throws -> PlatformPerceptionObservation {
        let barrier = await state.barrier(for: .perception)
        await state.record(
            .perception,
            deviceID: token.deviceID,
            sessionID: token.sessionID,
            detail: request.applicationID
        )
        await barrier.arriveAndWait()
        if let fault = await state.faults[.perception] {
            throw fault.error
        }
        guard let observation = await state.nextPerception(
            applicationID: request.applicationID,
            fallback: fixture.perceptionByApplicationID[request.applicationID]
        ) else {
            throw TrailError(
                code: .applicationNotForeground,
                message: "The requested fake application is not in the foreground."
            )
        }
        return observation
    }

    func openScreenStream() async throws -> any PlatformScreenStreamSubscription {
        let barrier = await state.barrier(for: .stream)
        await state.record(.stream, deviceID: token.deviceID, sessionID: token.sessionID)
        await barrier.arriveAndWait()
        if let fault = await state.faults[.stream] {
            throw fault.error
        }
        guard let subscription = fixture.screenStreamSubscription else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The fake screen stream is unavailable."
            )
        }
        return subscription
    }

    func startScreenVideo(_ request: ScreenVideoRequest) async throws -> any PlatformScreenVideoRecording {
        guard let screenVideo = fixture.screenVideo else {
            throw TrailError(code: .capabilityUnavailable, message: "The fake screen cannot be recorded.")
        }
        return try screenVideo.start(request)
    }

    func openVisualObservation() async throws -> any PlatformVisualObservationSubscription {
        let barrier = await state.barrier(for: .visual)
        await state.record(.visual, deviceID: token.deviceID, sessionID: token.sessionID)
        await barrier.arriveAndWait()
        if let fault = await state.faults[.visual] {
            throw fault.error
        }
        guard let subscription = fixture.visualObservationSubscription else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The fake visual observation is unavailable."
            )
        }
        return subscription
    }
}

private struct FakeInputDeviceSessionConnection: InputConnection, ScreenReaderStateConnection {
    let lifecycle: FakeConnectionLifecycle
    let token: GenerationToken
    let state: FakeAdapterState
    let fixture: FakeInputFixture
    var elementGrounding: ElementGrounding { fixture.elementGrounding }

    func ping() async throws {
        try await lifecycle.ping()
    }

    func shutdown() async -> SessionTeardownReport {
        await lifecycle.shutdown()
    }

    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        let barrier = await state.barrier(for: .input)
        await state.record(
            .input,
            deviceID: token.deviceID,
            sessionID: token.sessionID,
            detail: Self.detail(for: request.action) + (request.scrollsPastScreenReader ? "+pastScreenReader" : "")
        )
        await barrier.arriveAndWait()
        if let fault = await state.faults[.input] {
            throw fault.error
        }
        return try fixture.perform(request.action)
    }

    func screenReaderState() async throws -> ScreenReaderState? {
        fixture.screenReader
    }

    func performInteractivePointer(_ event: InteractivePointerEvent) async throws {
        let barrier = await state.barrier(for: .input)
        await state.record(
            .input,
            deviceID: token.deviceID,
            sessionID: token.sessionID,
            detail: "interactivePointer:\(event.phase.rawValue):\(event.sequence)"
        )
        await barrier.arriveAndWait()
        if let fault = await state.faults[.input] {
            throw fault.error
        }
        try fixture.performInteractivePointer(event)
    }

    private static func detail(for action: PlatformInputAction) -> String {
        switch action {
        case let .physical(value):
            let kind: InputActionKind = switch value {
            case .tap: .tap
            case .doubleTap: .doubleTap
            case .longPress: .longPress
            case .swipe: .swipe
            case .drag: .drag
            case .typeFocused: .type
            case .pressKey: .pressKey
            case .home: .home
            case .back: .back
            case .appSwitcher: .appSwitcher
            case .shake: .shake
            case .pressButton: .pressButton
            case .multiTouch: InputAction.physical(value).summary.kind
            }
            return "physical:\(kind.rawValue)"
        case let .element(value):
            let kind: InputActionKind = switch value {
            case .tap: .tap
            case .doubleTap: .doubleTap
            case .longPress: .longPress
            case .type: .type
            case .fill: .fill
            }
            return "element:\(kind.rawValue)"
        }
    }
}

private struct FakeOutputInputDeviceSessionConnection: ScreenOutputConnection, ScreenVideoConnection,
    PerceptionOutputConnection,
    InputConnection, ScreenStreamOutputConnection, VisualOutputConnection, ScreenReaderStateConnection
{
    func screenReaderState() async throws -> ScreenReaderState? {
        inputFixture.screenReader
    }

    let lifecycle: FakeConnectionLifecycle
    let token: GenerationToken
    let state: FakeAdapterState
    let outputFixture: FakeOutputFixture
    let inputFixture: FakeInputFixture
    var elementGrounding: ElementGrounding { inputFixture.elementGrounding }
    /// A foldable stream device; without it the device has no hinge.
    let foldFixture: FakeFoldFixture?

    func ping() async throws {
        try await lifecycle.ping()
    }

    func shutdown() async -> SessionTeardownReport {
        await lifecycle.shutdown()
    }

    func screenGeometry() async throws -> ScreenGeometry {
        try await FakeOutputDeviceSessionConnection(
            lifecycle: lifecycle,
            token: token,
            state: state,
            fixture: outputFixture
        ).screenGeometry()
    }

    func captureScreenshot() async throws -> PlatformScreenshot {
        try await FakeOutputDeviceSessionConnection(
            lifecycle: lifecycle,
            token: token,
            state: state,
            fixture: outputFixture
        ).captureScreenshot()
    }

    func capturePerception(
        _ request: PerceptionRequest
    ) async throws -> PlatformPerceptionObservation {
        try await FakeOutputDeviceSessionConnection(
            lifecycle: lifecycle,
            token: token,
            state: state,
            fixture: outputFixture
        ).capturePerception(request)
    }

    func openScreenStream() async throws -> any PlatformScreenStreamSubscription {
        try await FakeOutputDeviceSessionConnection(
            lifecycle: lifecycle,
            token: token,
            state: state,
            fixture: outputFixture
        ).openScreenStream()
    }

    func startScreenVideo(_ request: ScreenVideoRequest) async throws -> any PlatformScreenVideoRecording {
        try await FakeOutputDeviceSessionConnection(
            lifecycle: lifecycle,
            token: token,
            state: state,
            fixture: outputFixture
        ).startScreenVideo(request)
    }

    func openVisualObservation() async throws -> any PlatformVisualObservationSubscription {
        try await FakeOutputDeviceSessionConnection(
            lifecycle: lifecycle,
            token: token,
            state: state,
            fixture: outputFixture
        ).openVisualObservation()
    }

    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        try await FakeInputDeviceSessionConnection(
            lifecycle: lifecycle,
            token: token,
            state: state,
            fixture: inputFixture
        ).performInput(request)
    }

    func performInteractivePointer(_ event: InteractivePointerEvent) async throws {
        try await FakeInputDeviceSessionConnection(
            lifecycle: lifecycle,
            token: token,
            state: state,
            fixture: inputFixture
        ).performInteractivePointer(event)
    }
}

/// The output and input fake on a device that can close its keyboard.
private struct FakeKeyboardDeviceSessionConnection: PerceptionOutputConnection, InputConnection,
    KeyboardDismissingInput
{
    let base: FakeOutputInputDeviceSessionConnection
    let dismiss: @Sendable () -> Bool
    var elementGrounding: ElementGrounding { base.elementGrounding }

    func ping() async throws {
        try await base.ping()
    }

    func shutdown() async -> SessionTeardownReport {
        await base.shutdown()
    }

    func capturePerception(_ request: PerceptionRequest) async throws -> PlatformPerceptionObservation {
        try await base.capturePerception(request)
    }

    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        try await base.performInput(request)
    }

    func dismissKeyboard() async throws -> Bool {
        await base.state.record(
            .input,
            deviceID: base.token.deviceID,
            sessionID: base.token.sessionID,
            detail: "keyboard:dismiss"
        )
        return dismiss()
    }
}

private actor FakeConnectionLifecycle {
    private let token: GenerationToken
    private let state: FakeAdapterState
    private var didShutdown = false

    init(token: GenerationToken, state: FakeAdapterState) {
        self.token = token
        self.state = state
    }

    func ping() async throws {
        let barrier = await state.barrier(for: .ping)
        await state.record(.ping, deviceID: token.deviceID, sessionID: token.sessionID)
        await barrier.arriveAndWait()
        if let fault = await state.faults[.ping] {
            throw fault.error
        }
    }

    func prepareShutdown() async {
        await state.record(.prepareShutdown, deviceID: token.deviceID, sessionID: token.sessionID)
    }

    func shutdown() async -> SessionTeardownReport {
        if didShutdown {
            return SessionTeardownReport(resourceAbsenceProven: true)
        }
        didShutdown = true
        let barrier = await state.barrier(for: .shutdown)
        await state.record(.shutdown, deviceID: token.deviceID, sessionID: token.sessionID)
        await barrier.arriveAndWait()

        if let fault = await state.faults[.shutdown] {
            if fault.resourceAbsenceProven {
                await state.rollbackSetup(for: token, absenceProven: true)
                await state.deactivate(token)
            }
            let report = SessionTeardownReport(
                resourceAbsenceProven: fault.resourceAbsenceProven,
                failures: [
                    CleanupFailure(
                        resource: token.sessionID,
                        code: fault.error.code,
                        message: fault.error.message
                    ),
                ]
            )
            await recordShutdownCompletion()
            return report
        }

        let proven = await state.teardownAbsenceProven
        if proven {
            await state.rollbackSetup(for: token, absenceProven: true)
            await state.deactivate(token)
        }
        let report = SessionTeardownReport(resourceAbsenceProven: proven)
        await recordShutdownCompletion()
        return report
    }

    private func recordShutdownCompletion() async {
        let barrier = await state.barrier(for: .shutdownComplete)
        await state.record(
            .shutdownComplete,
            deviceID: token.deviceID,
            sessionID: token.sessionID
        )
        await barrier.arriveAndWait()
    }
}

private extension FakeAdapterState {
    func resourceLedgerInputs() -> (
        activeConnections: Int,
        barriers: [FakeStageBarrier]
    ) {
        (activeSessions.count, Array(barriers.values))
    }

    func setDevices(_ value: [DeviceDescriptor]) {
        devices = value
    }

    func setOutputFixture(_ value: FakeOutputFixture?) {
        outputFixture = value
    }

    func setInputFixture(_ value: FakeInputFixture?) {
        inputFixture = value
    }

    func setPerceptionSequence(
        _ observations: [PlatformPerceptionObservation],
        applicationID: String
    ) {
        perceptionSequences[applicationID] = observations
        perceptionSequenceIndices[applicationID] = 0
    }

    func nextPerception(
        applicationID: String,
        fallback: PlatformPerceptionObservation?
    ) -> PlatformPerceptionObservation? {
        guard let sequence = perceptionSequences[applicationID], !sequence.isEmpty else {
            return fallback
        }
        let index = perceptionSequenceIndices[applicationID, default: 0]
        perceptionSequenceIndices[applicationID] = index + 1
        return sequence[min(index, sequence.count - 1)]
    }

    func setFault(_ fault: FakeStageFault?, at stage: FakeSessionStage) {
        faults[stage] = fault
    }

    func setSetupFault(_ fault: FakeStageFault?, at resource: FakeSessionSetupResource) {
        setupFaults[resource] = fault
    }

    func setPreferredRoute(_ value: Bool, of deviceID: DeviceID) {
        if value { preferredRoutes.insert(deviceID) } else { preferredRoutes.remove(deviceID) }
    }

    func setLivePowerState(_ value: DeviceObservedState?, of deviceID: DeviceID) {
        livePowerStates[deviceID] = value
    }

    func setTeardownAbsenceProven(_ value: Bool) {
        teardownAbsenceProven = value
    }

    func setRecoveryAbsenceProven(_ value: Bool) {
        recoveryAbsenceProven = value
    }

    func activate(_ token: GenerationToken) -> Bool {
        guard activeSessions[token.sessionID] == nil,
              !activeSessions.values.contains(where: {
                  $0.deviceID == token.deviceID && $0.ordinal == token.ordinal
              })
        else {
            return false
        }
        activeSessions[token.sessionID] = token
        return true
    }

    func performTransactionalSetup(for token: GenerationToken) -> FakeStageFault? {
        setupTokens[token.sessionID] = token
        for resource in FakeSessionSetupResource.allCases {
            activeSetupResources[token.sessionID, default: []].append(resource)
            recordSetup(.started, resource: resource, token: token)
            if let fault = setupFaults[resource] {
                rollbackSetup(for: token, absenceProven: fault.resourceAbsenceProven)
                return fault
            }
        }
        return nil
    }

    func rollbackSetup(for token: GenerationToken, absenceProven: Bool) {
        guard let resources = activeSetupResources[token.sessionID] else { return }
        for resource in resources.reversed() {
            recordSetup(.rolledBack, resource: resource, token: token)
        }
        if absenceProven {
            activeSetupResources.removeValue(forKey: token.sessionID)
            setupTokens.removeValue(forKey: token.sessionID)
        }
    }

    func activeSetupResourceCount(for deviceID: DeviceID?) -> Int {
        guard let deviceID else {
            return activeSetupResources.values.reduce(0) { $0 + $1.count }
        }
        let sessionIDs = setupTokens.values
            .filter { $0.deviceID == deviceID }
            .map(\.sessionID)
        return sessionIDs.reduce(0) { count, sessionID in
            count + (activeSetupResources[sessionID]?.count ?? 0)
        }
    }

    func clearSetupResources(for deviceID: DeviceID) {
        let tokens = Array(setupTokens.values.filter { $0.deviceID == deviceID })
        for token in tokens {
            rollbackSetup(for: token, absenceProven: true)
        }
    }

    func recordSetup(
        _ action: FakeSessionSetupJournalAction,
        resource: FakeSessionSetupResource,
        token: GenerationToken
    ) {
        sequence &+= 1
        setupJournal.append(
            FakeSessionSetupJournalEntry(
                sequence: sequence,
                deviceID: token.deviceID,
                sessionID: token.sessionID,
                resource: resource,
                action: action
            )
        )
    }

    func deactivate(_ token: GenerationToken) {
        guard activeSessions[token.sessionID] == token else { return }
        activeSessions.removeValue(forKey: token.sessionID)
    }

    func clearActiveSessions(for deviceID: DeviceID) {
        activeSessions = activeSessions.filter { $0.value.deviceID != deviceID }
    }
}

extension FakeOutputInputDeviceSessionConnection: DeviceFoldConnection {
    private func requireFold() throws -> FakeFoldFixture {
        guard let foldFixture else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Session's device has no hinge to read or move.",
                details: [.init(key: "capability", value: "fold")]
            )
        }
        return foldFixture
    }

    func foldState() async throws -> DeviceFoldState {
        try requireFold().state()
    }

    func changeFold(_ request: DeviceFoldChangeRequest) async throws -> DeviceFoldState {
        try requireFold().apply(request)
    }

    func driveFold(_ drive: DeviceFoldDrive) async throws {
        try requireFold().drive(drive)
    }
}

extension FakeOutputInputDeviceSessionConnection: DeviceOrientationConnection {
    func setDeviceOrientation(_ orientation: DevicePhysicalOrientation) async throws {
        try requireFold().turn(orientation)
    }
}
