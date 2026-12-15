import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// One source per device. Selecting a file or speech arms it until the app starts recording. A
/// choice made while another is still preparing replaces it: the newest choice wins.
public actor MicrophoneController {
    private enum Capture {
        case active(since: UInt64)
        case paused(elapsed: UInt64)

        var injecting: Bool {
            if case .active = self { return true }
            return false
        }

        func duration(at now: UInt64) -> Double {
            switch self {
            case let .active(since): Double(now - since) / 1_000_000_000
            case let .paused(elapsed): Double(elapsed) / 1_000_000_000
            }
        }
    }

    private struct Input {
        let selection: MicrophoneSelection
        var capture: Capture?
        var level: Double?
        var audioDuration: Double?
        var listener: Task<Void, Never>?
    }

    private static let logger = TrailLogger(.tools, "microphone")
    private let provider: (any MicrophoneProvider)?
    private let clock: any RuntimeClock
    private let timestamp: @Sendable () -> Double
    private let onEvent: @Sendable (DeviceID, MicrophoneEvent) -> Void
    private let onHeard: @Sendable (MicrophoneSelection) -> Void
    private var inputs: [DeviceID: Input] = [:]
    private var history: [DeviceID: [MicrophoneEvent]] = [:]
    private var observers: [DeviceID: [UUID: AsyncStream<MicrophoneState>.Continuation]] = [:]
    private var preparing: [DeviceID: Task<Void, Error>] = [:]
    private var stopping: [DeviceID: Task<Void, Error>] = [:]
    private var closed = false

    public init(
        provider: (any MicrophoneProvider)? = nil,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        timestamp: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
        onEvent: @escaping @Sendable (DeviceID, MicrophoneEvent) -> Void = { _, _ in },
        onHeard: @escaping @Sendable (MicrophoneSelection) -> Void = { _ in }
    ) {
        self.provider = provider
        self.clock = clock
        self.timestamp = timestamp
        self.onEvent = onEvent
        self.onHeard = onHeard
    }

    /// Republishes every device's state on each change of the Mac's inputs, until the stream ends.
    public func followHostInputs() async {
        guard let provider else { return }
        for await _ in provider.hostInputChanges() {
            guard !closed else { return }
            republish()
        }
    }

    public func state(deviceID: DeviceID) -> MicrophoneState {
        let physical = deviceID.namespace.environment == .physical
        let sources = physical ? [] : provider?.supportedSources(for: deviceID) ?? []
        let reason: String?
        switch deviceID.namespace {
        case _ where !sources.isEmpty: reason = nil
        case _ where !physical && provider?.unsupportedReason(for: deviceID) != nil:
            reason = provider?.unsupportedReason(for: deviceID)
        case .iOSDevice, .androidDevice: reason = "physicalDevice"
        case .androidEmulator: reason = "androidCaptureUnavailable"
        case .iOSSimulator: reason = "unavailable"
        }
        let input = inputs[deviceID]
        let offersHost = sources.contains("host")
        return MicrophoneState(
            deviceID: deviceID.rawValue,
            supportedSources: sources,
            unsupportedReason: reason,
            source: sources.isEmpty ? "unsupported" : input?.selection.source ?? "off",
            applicationID: input?.selection.applicationID,
            injecting: input?.capture?.injecting == true,
            pending: input?.selection.source == "releasing",
            permission: sources.isEmpty ? "unavailable" : provider?.permission(for: deviceID) ?? "unavailable",
            history: history[deviceID] ?? [],
            level: input?.level,
            selection: input.map(\.selection).flatMap { $0.source == "releasing" ? nil : $0 },
            audioDuration: input?.audioDuration,
            inputs: offersHost ? provider?.hostInputs ?? [] : [],
            defaultInput: offersHost ? provider?.defaultHostInput : nil
        )
    }

    public func changes(deviceID: DeviceID) -> AsyncStream<MicrophoneState> {
        let (stream, continuation) = AsyncStream<MicrophoneState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.yield(state(deviceID: deviceID))
        guard !closed else {
            continuation.finish()
            return stream
        }
        let id = UUID()
        observers[deviceID, default: [:]][id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id, deviceID: deviceID) }
        }
        return stream
    }

    private func removeObserver(_ id: UUID, deviceID: DeviceID) {
        observers[deviceID]?[id] = nil
        if observers[deviceID]?.isEmpty == true { observers[deviceID] = nil }
    }

    /// Sends every observer the current state again: the sources a device offers changed outside a
    /// selection (Trail Microphone was installed or removed).
    public func republish() {
        for deviceID in observers.keys { publish(deviceID) }
    }

    private func publish(_ deviceID: DeviceID) {
        guard let listeners = observers[deviceID] else { return }
        let snapshot = state(deviceID: deviceID)
        for listener in listeners.values { listener.yield(snapshot) }
    }

    public func set(
        _ selection: MicrophoneSelection,
        using access: DeviceSessionAccess
    ) async throws -> MicrophoneState {
        try Task.checkCancellation()
        let deviceID = access.deviceID
        guard !closed else { throw CancellationError() }
        guard stopping[deviceID] == nil else {
            throw TrailError(code: .claimConflict, message: "The microphone source is changing. Try again.", retryable: true)
        }
        // The newest choice wins: one still preparing is cancelled, and this one starts after it ends.
        let replaced = preparing.removeValue(forKey: deviceID)
        replaced?.cancel()
        let current = state(deviceID: deviceID)
        try current.requireSupport()
        let validated = try selection.validated(for: deviceID, previousApplicationID: current.applicationID)
        if validated.source == "off" {
            try await stop(deviceID: deviceID, explicit: true)
            return state(deviceID: deviceID)
        }
        guard let provider, current.supportedSources.contains(validated.source) else {
            let options = current.supportedSources.joined(separator: ", ")
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This device supports \(options). Use off to restore the previous input."
            )
        }

        // A provider can start and finish inside set(). Queue in order until the replacement
        // commits so a failed preparation never contributes events to the current capture.
        let initial = Mutex<[MicrophoneProviderEvent]?>([])
        let (events, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        let preparation = Task {
            _ = await replaced?.result
            try Task.checkCancellation()
            try await provider.set(validated, using: access) { event in
                initial.withLock { buffer in
                    if buffer != nil { buffer?.append(event) }
                    else { sink.yield(event) }
                }
            }
        }
        preparing[deviceID] = preparation
        defer {
            if preparing[deviceID] == preparation { preparing[deviceID] = nil }
            // Host authorization applies to every simulator, including idle ones.
            if current.permission != provider.permission(for: deviceID) {
                for observed in observers.keys { publish(observed) }
            }
        }
        do {
            try await withTaskCancellationHandler {
                try await preparation.value
            } onCancel: {
                preparation.cancel()
            }
        } catch {
            sink.finish()
            if preparing[deviceID] != preparation, error is CancellationError { throw Self.replaced }
            if preparing[deviceID] == preparation, inputs[deviceID] == nil,
               (error as? TrailError)?.code == .actionOutcomeUnknown {
                inputs[deviceID] = Input(selection: .init(source: "releasing"))
                record("failed", selection: validated, deviceID: deviceID)
                publish(deviceID)
            }
            throw error
        }
        guard preparing[deviceID] == preparation else {
            sink.finish()
            throw Self.replaced
        }
        guard !preparation.isCancelled, !Task.isCancelled, !closed else {
            sink.finish()
            await stop(deviceID: deviceID)
            throw CancellationError()
        }

        endCurrentInput(deviceID)
        inputs[deviceID] = Input(selection: validated)
        record("selected", selection: validated, deviceID: deviceID)
        // Include the initial activity snapshot in the command response, even when
        // the selected app opened the microphone before the route was selected.
        let snapshot = initial.withLock { buffer in
            defer { buffer = nil }
            return buffer ?? []
        }
        // Silence plays nothing and keeps no listener, so it never tracks a capture: a start it
        // saw here would have no finish.
        if validated.source != "silence" {
            for event in snapshot { receive(event, deviceID: deviceID, notify: false) }
        }
        publish(deviceID)
        if inputs[deviceID]?.selection != validated || validated.source == "silence" {
            sink.finish()
        } else {
            inputs[deviceID]?.listener = Task { [weak self] in
                for await event in events {
                    guard let self else { return }
                    await self.receive(event, deviceID: deviceID)
                }
            }
        }
        return state(deviceID: deviceID)
    }

    private static let replaced = TrailError(code: .cancelled, message: "A newer microphone choice replaced this one.")

    private func receive(_ event: MicrophoneProviderEvent, deviceID: DeviceID, notify: Bool = true) {
        // A queued callback from an old listener may reach the actor after a replacement.
        guard !Task.isCancelled, let input = inputs[deviceID] else { return }
        switch event {
        case let .prepared(duration):
            guard duration.isFinite, duration >= 0 else { return }
            inputs[deviceID]?.audioDuration = duration
        case .started:
            guard input.capture == nil else { return }
            inputs[deviceID]?.capture = .active(since: clock.now())
            record("started", selection: input.selection, deviceID: deviceID)
            if input.selection.source == "speech" || input.selection.source == "file" { onHeard(input.selection) }
        case .paused:
            guard input.selection.source == "host", case let .active(since) = input.capture else { return }
            inputs[deviceID]?.capture = .paused(elapsed: clock.now() - since)
            inputs[deviceID]?.level = 0
        case .resumed:
            guard input.selection.source == "host", case let .paused(elapsed) = input.capture else { return }
            inputs[deviceID]?.capture = .active(since: clock.now() - elapsed)
        case let .level(sample):
            guard input.capture?.injecting == true, sample.isFinite else { return }
            let level = min(1, max(0, sample))
            guard input.level != level else { return }
            inputs[deviceID]?.level = level
        case let .finished(duration):
            // The source stays selected: the next recording plays it again from the start.
            guard input.capture != nil else { return }
            inputs[deviceID]?.capture = nil
            inputs[deviceID]?.level = nil
            record("finished", selection: input.selection, deviceID: deviceID, duration: duration)
        case .failed:
            endCurrentInput(deviceID, failed: true)
        case .released:
            // The input is the device's own again: off, not silence.
            endCurrentInput(deviceID, failed: true)
            if notify { publish(deviceID) }
            return
        }
        if inputs[deviceID] == nil, provider?.supportedSources(for: deviceID).contains("silence") == true {
            inputs[deviceID] = Input(selection: .init(source: "silence", applicationID: input.selection.applicationID))
        }
        if notify { publish(deviceID) }
    }

    private func endCurrentInput(_ deviceID: DeviceID, duration: Double? = nil, failed: Bool = false) {
        guard let input = inputs.removeValue(forKey: deviceID) else { return }
        input.listener?.cancel()
        guard failed || input.capture != nil || duration != nil else { return }
        let elapsed = input.capture?.duration(at: clock.now())
        record(
            failed ? "failed" : "finished",
            selection: input.selection,
            deviceID: deviceID,
            duration: duration ?? elapsed
        )
    }

    private func record(
        _ kind: String, selection: MicrophoneSelection, deviceID: DeviceID, duration: Double? = nil
    ) {
        let event = MicrophoneEvent(
            source: selection.source,
            kind: kind,
            timestamp: timestamp(),
            duration: duration,
            text: selection.text,
            fileName: selection.path.map { URL(fileURLWithPath: $0).lastPathComponent }
        )
        var events = history[deviceID] ?? []
        events.append(event)
        // JSON escaping can expand a byte to six bytes. Keep room for fixed fields and
        // the response envelope even when every event contains a long utterance.
        var remaining = 32 * 1024
        let recent = events.suffix(100).reversed().prefix { item in
            remaining -= (item.text?.utf8.count ?? 0) + (item.fileName?.utf8.count ?? 0)
            return remaining >= 0
        }
        history[deviceID] = Array(recent.reversed())
        onEvent(deviceID, event)
    }

    public func stop(deviceID: DeviceID, endingSession: Bool = false) async {
        do {
            try await stop(deviceID: deviceID, explicit: false)
        } catch {
            Self.logger.debug("Could not release microphone simulation: \(error: error)")
            if endingSession {
                await provider?.discard(deviceID: deviceID)
                inputs[deviceID] = nil
                publish(deviceID)
            }
        }
    }

    private func stop(deviceID: DeviceID, explicit: Bool) async throws {
        if let task = stopping[deviceID] {
            try await task.value
            return
        }
        let preparation = preparing.removeValue(forKey: deviceID)
        guard inputs[deviceID] != nil || preparation != nil else { return }
        preparation?.cancel()
        let previous = inputs[deviceID]?.selection
        endCurrentInput(deviceID)
        // Keep a failed release retryable without claiming that a native route mutes the app.
        if provider?.supportedSources(for: deviceID).contains("silence") == true {
            inputs[deviceID] = Input(selection: .init(source: "silence", applicationID: previous?.applicationID))
        } else {
            inputs[deviceID] = Input(selection: .init(source: "releasing"))
        }
        let task = Task<Void, Error> {
            defer {
                stopping[deviceID] = nil
                publish(deviceID)
            }
            _ = await preparation?.result
            do {
                try await provider?.stop(deviceID: deviceID)
            } catch {
                record("failed", selection: .init(source: "off"), deviceID: deviceID)
                throw error
            }
            inputs[deviceID] = nil
            if explicit { record("selected", selection: .init(source: "off"), deviceID: deviceID) }
        }
        stopping[deviceID] = task
        try await task.value
    }

    public func shutdown() async {
        closed = true
        let devices = Set(inputs.keys).union(preparing.keys).union(stopping.keys)
        for deviceID in devices { await stop(deviceID: deviceID, endingSession: true) }
        for listeners in observers.values {
            for listener in listeners.values { listener.finish() }
        }
        observers.removeAll()
    }
}
