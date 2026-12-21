import Foundation
import Synchronization
import TrailIOSDevice
import TrailIOSShared
import TrailRuntime
import TrailTools

/// VoiceOver on a physical iPhone or iPad:
/// - `state`, `enable` and `disable` go over `IOSDeviceConfigurationActions`.
/// - All 16 `ScreenReaderCommand` cases run as VoiceOver key chords through the Universal Control virtual keyboard when
///   VoiceOver is on (`IOSDeviceVoiceOverKeys`, `path: .keyboard`): the only host input VoiceOver reads on iOS 26.
/// - `moveScreenReaderCursor(to: .point)` stays a one-finger touch (`path: .gesture`) on iOS 27+; on iOS 26 host
///   touches reach the app, not VoiceOver, so it is refused with `physical_unsupported` before any VoiceOver read
///   (an `.element` target is resolved from the tree first, so an unknown id answers `target_not_found` there).
/// - Speech and cursor are read from the log of VoiceOver's own process (`IOSDeviceVoiceOverSpeech`, one reader per
///   connection generation, a thin source over the shared `VoiceOverLogJournal` of `TrailIOSShared`; the iOS
///   Simulator provider reads the same log through the same journal, maps it with the same code
///   (`VoiceOverPhrase.screenReaderUtterance`) and waits for the receipt with the same `VoiceOverReceiptWait`).
///   A command or point move returns what was said and where the cursor is after it, FAST
///   (speech arrives ~220 ms after the key; reading the tree took 2.5-5 s): the receipt's cursor
///   is the log's label and application (bundle id) plus its frame normalized by the screen's viewport in points
///   (`screenViewportInPoints`: cached lockdown size and orientation, no tree), with NO `elementID`. `read cursor`
///   and the cursor topic still match the tree by geometry (`ScreenReaderCursorMatch`) and give the `elementID`.
///   `read speech` and `read cursor` read the same journal, and the reader's signal feeds the speech and cursor
///   topics without a poll. A reader that cannot open never blocks a key: the receipt is then empty.
/// - App announcements (`UIAccessibility.post(.announcement)`) come from the same log: VoiceOver logs a
///   `Received note: Announcement.` line before it speaks the text, so they are read apart from element speech, with
///   their own marks. The application id is not resolved (the log has a pid and a process name, no bundle id).
/// - Moving the cursor to an `.element` resolves it to its activation point (else its frame's centre) from the
///   tree (`ScreenReaderCursorMatch.activationPoint`, the rule the other providers use) and moves by point.
/// - The speech stream answers `capabilityUnavailable` with `physical_unsupported`.
///
/// - turning the reader on or off needs a confirmation (`screenReader.toggle`, once per Session).
/// - what the device had is written to the restore ledger BEFORE the change and put back at the end of the
///   Session (`IOSDeviceStateRestorer`). A toggle that finds the reader already in the asked state changes nothing,
///   so it asks nothing and records nothing.
/// - Signal: the daemon's own screen reader signal fires after every toggle made through it (`screenReaderState`
///   topic); a change made on the device itself is covered by the topic's safety read.
extension IOSDeviceToolsProvider: ScreenReaderToolProvider {
    public func screenReaderState(for context: ToolSessionContext) async throws -> ScreenReaderState {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        return try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .screenReader,
            operation: ScreenReaderOperation.state,
            missing: .osVersion,
            kind: .read
        ) { connection in
            try await Self.readScreenReaderState(controller: IOSDeviceVoiceOverActions(connection: connection))
        }
    }

    public func setScreenReaderEnabled(
        _ enabled: Bool,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderState {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let changeGuard = IOSDeviceSessionChangeGuard(access: context.access)
        return try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .screenReader,
            operation: enabled ? ScreenReaderOperation.enable : ScreenReaderOperation.disable,
            missing: .osVersion,
            kind: .change
        ) { connection in
            try await Self.setScreenReader(
                enabled,
                controller: IOSDeviceVoiceOverActions(connection: connection),
                changeGuard: changeGuard
            )
        }
    }

    public func performScreenReaderCommand(
        _ command: ScreenReaderCommand,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderCommandDispatch {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let operation = ScreenReaderOperation.command(command)
        let sent = try await runScreenReaderInputCall(context, operation: operation) { connection in
            try await Self.sendScreenReaderCommand(
                command,
                controller: IOSDeviceVoiceOverActions(connection: connection),
                keySender: ConnectionKeyChordSender(connection: connection),
                reader: IOSDeviceVoiceOverSpeech.attached(to: connection)
            )
        }
        return ScreenReaderCommandDispatch { [self] in
            let reading = try await observe(sent, context, operation: operation)
            return Self.payload(from: reading, effectKnown: !Self.changesOnlyTheRotor(command))
        }
    }

    public func moveScreenReaderCursor(
        to target: ScreenReaderCursorTarget,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderCommandDispatch {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        // An element is resolved to its point by the shared rule, from the tree, before any device input.
        let target: ScreenReaderCursorTarget = switch target {
        case .point: target
        case let .element(id):
            .point(try ScreenReaderCursorMatch.activationPoint(ofElement: id, in: try await accessibilityTree(for: context)))
        }
        let operation = ScreenReaderOperation.cursorMove
        let sent = try await runScreenReaderInputCall(context, operation: operation) { connection in
            try await Self.sendScreenReaderCursorMove(
                to: target,
                controller: IOSDeviceVoiceOverActions(connection: connection),
                touchSender: ConnectionMultiTouchSender(connection: connection),
                voiceOverReadsHostTouch: connection.voiceOverReadsHostTouch,
                reader: IOSDeviceVoiceOverSpeech.attached(to: connection)
            )
        }
        return ScreenReaderCommandDispatch { [self] in
            Self.payload(from: try await observe(sent, context, operation: operation))
        }
    }

    /// What VoiceOver said after a sent input, then the screen viewport its cursor is placed in. Runs after the
    /// device's order is released: the reader is the connection generation's, not the call's.
    private func observe(
        _ sent: IOSDeviceScreenReaderSent,
        _ context: ToolSessionContext,
        operation: String
    ) async throws -> IOSDeviceScreenReaderReading {
        let reading = try await sent.observe()
        guard reading.cursorAfter != nil else { return reading }
        return try await runScreenReaderInputCall(context, operation: operation) { connection in
            await reading.withViewport(connection)
        }
    }

    public func screenReaderCursor(for context: ToolSessionContext) async throws -> ScreenReaderCursor? {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let cursor = try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .screenReader,
            operation: ScreenReaderOperation.cursorRead,
            missing: .osVersion,
            kind: .read
        ) { connection in
            try await Self.readScreenReaderCursor(
                controller: IOSDeviceVoiceOverActions(connection: connection),
                reader: IOSDeviceVoiceOverSpeech.attached(to: connection)
            )
        }
        guard let cursor else { return nil }
        let tree = try await accessibilityTree(for: context)
        return Self.cursor(cursor, in: tree)
    }

    public func screenReaderSpeech(
        since mark: ScreenReaderSpeechMark?,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderSpeechProviderPayload {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        return try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .screenReader,
            operation: ScreenReaderOperation.speechRead,
            missing: .osVersion,
            kind: .read
        ) { connection in
            try await Self.readScreenReaderSpeech(
                since: mark,
                controller: IOSDeviceVoiceOverActions(connection: connection),
                reader: IOSDeviceVoiceOverSpeech.attached(to: connection)
            )
        }
    }

    public func applicationAnnouncements(
        since mark: ScreenReaderSpeechMark?,
        for context: ToolSessionContext
    ) async throws -> ApplicationAnnouncementsProviderPayload {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        return try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .screenReader,
            operation: ScreenReaderOperation.announcementsRead,
            missing: .osVersion,
            kind: .read
        ) { connection in
            try await Self.readApplicationAnnouncements(
                since: mark,
                controller: IOSDeviceVoiceOverActions(connection: connection),
                reader: IOSDeviceVoiceOverSpeech.attached(to: connection)
            )
        }
    }

    // MARK: Steps (take the controller and the guard, not the Session: tested with fakes)

    static func readScreenReaderState(controller: any IOSDeviceVoiceOverControlling) async throws -> ScreenReaderState {
        ScreenReaderState(enabled: try await controller.isEnabled(), reader: .voiceOver)
    }

    static func setScreenReader(
        _ enabled: Bool,
        controller: any IOSDeviceVoiceOverControlling,
        changeGuard: any IOSDeviceChangeGuarding
    ) async throws -> ScreenReaderState {
        // The original is read first: a device that refuses to say what it has is not changed (nothing could put
        // it back).
        let original = try await controller.isEnabled()
        guard original != enabled else {
            return ScreenReaderState(enabled: original, reader: .voiceOver)
        }
        try await changeGuard.confirm(ConfirmationRequest(
            effect: .screenReaderToggle,
            summary: enabled
                ? "Turns VoiceOver on for this iPhone until the Session ends; Trail then puts it back."
                : "Turns VoiceOver off for this iPhone until the Session ends; Trail then puts it back."
        ))
        // Before the change; the ledger keeps the first original of the Session, so a second toggle never
        // overwrites what the person had.
        try await changeGuard.recordRestore(.screenReaderVoiceOver, original: IOSDeviceVoiceOverRestore(enabled: original))
        try await controller.setEnabled(enabled)
        return ScreenReaderState(enabled: try await controller.isEnabled(), reader: .voiceOver)
    }

    static func performScreenReaderCommand(
        _ command: ScreenReaderCommand,
        controller: any IOSDeviceVoiceOverControlling,
        keySender: any IOSDeviceKeyChordSending,
        reader: any IOSDeviceVoiceOverSpeechReading,
        timing: IOSDeviceScreenReaderTiming = .standard
    ) async throws -> IOSDeviceScreenReaderReading {
        try await sendScreenReaderCommand(
            command, controller: controller, keySender: keySender, reader: reader, timing: timing
        ).observe()
    }

    /// Sends the command; the returned value waits for what VoiceOver says after it.
    static func sendScreenReaderCommand(
        _ command: ScreenReaderCommand,
        controller: any IOSDeviceVoiceOverControlling,
        keySender: any IOSDeviceKeyChordSending,
        reader: any IOSDeviceVoiceOverSpeechReading,
        timing: IOSDeviceScreenReaderTiming = .standard
    ) async throws -> IOSDeviceScreenReaderSent {
        try await requireVoiceOverOn(controller: controller)
        let chord = IOSDeviceVoiceOverKeys.chord(for: command)
        IOSDeviceToolsLog.screenReader.debug(
            "physical device voiceover key chord",
            ["command": .private(command.rawValue), "usages": .public(chord)]
        )
        // Pressing an item or escaping can bring up another screen, which VoiceOver then reads.
        let wait = command == .activate || command == .escape ? timing.navigatingWait : timing.wait
        return try await send(path: .keyboard, wait: wait, quiet: timing.quiet, reader: reader) {
            try await keySender.sendKeyChord(chord)
        }
    }

    static func moveScreenReaderCursor(
        to target: ScreenReaderCursorTarget,
        controller: any IOSDeviceVoiceOverControlling,
        touchSender: any IOSDeviceMultiTouchSending,
        voiceOverReadsHostTouch: Bool,
        reader: any IOSDeviceVoiceOverSpeechReading,
        timing: IOSDeviceScreenReaderTiming = .standard,
        pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> IOSDeviceScreenReaderReading {
        try await sendScreenReaderCursorMove(
            to: target,
            controller: controller,
            touchSender: touchSender,
            voiceOverReadsHostTouch: voiceOverReadsHostTouch,
            reader: reader,
            timing: timing,
            pause: pause
        ).observe()
    }

    /// Puts a finger on the point; the returned value waits for what VoiceOver says after it.
    static func sendScreenReaderCursorMove(
        to target: ScreenReaderCursorTarget,
        controller: any IOSDeviceVoiceOverControlling,
        touchSender: any IOSDeviceMultiTouchSending,
        voiceOverReadsHostTouch: Bool,
        reader: any IOSDeviceVoiceOverSpeechReading,
        timing: IOSDeviceScreenReaderTiming = .standard,
        pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> IOSDeviceScreenReaderSent {
        // The caller resolves an `.element` to its point (`ScreenReaderCursorMatch.activationPoint`).
        guard case let .point(point) = target else {
            throw screenReaderUnsupported(ScreenReaderOperation.cursorMove)
        }
        // Before any device read: on iOS 26 a touch from the host never reaches VoiceOver.
        guard voiceOverReadsHostTouch else {
            throw pointMoveUnsupportedOnIOS26()
        }
        try await requireVoiceOverOn(controller: controller)
        return try await send(path: .gesture, wait: timing.wait, quiet: timing.quiet, reader: reader) {
            try await IOSDeviceVoiceOverGestures.perform(
                frames: IOSDeviceVoiceOverGestures.frames(forExplorePoint: point),
                using: touchSender,
                pause: pause
            )
        }
    }

    /// The last cursor VoiceOver focused, `nil` with VoiceOver off or before one was seen since the reader opened.
    static func readScreenReaderCursor(
        controller: any IOSDeviceVoiceOverControlling,
        reader: any IOSDeviceVoiceOverSpeechReading
    ) async throws -> VoiceOverCursor? {
        guard try await controller.isEnabled() else { return nil }
        try await startForRead(reader, operation: ScreenReaderOperation.cursorRead)
        return await reader.cursor()
    }

    static func readScreenReaderSpeech(
        since mark: ScreenReaderSpeechMark?,
        controller: any IOSDeviceVoiceOverControlling,
        reader: any IOSDeviceVoiceOverSpeechReading
    ) async throws -> ScreenReaderSpeechProviderPayload {
        guard try await controller.isEnabled() else {
            // Nothing is said with VoiceOver off; no stream is opened to say so.
            return ScreenReaderSpeechProviderPayload(utterances: [], next: mark ?? ScreenReaderSpeechMark(0))
        }
        try await startForRead(reader, operation: ScreenReaderOperation.speechRead)
        let speech = await reader.speech(since: mark?.value)
        return ScreenReaderSpeechProviderPayload(
            utterances: utterances(speech.phrases),
            next: ScreenReaderSpeechMark(speech.next)
        )
    }

    static func readApplicationAnnouncements(
        since mark: ScreenReaderSpeechMark?,
        controller: any IOSDeviceVoiceOverControlling,
        reader: any IOSDeviceVoiceOverSpeechReading
    ) async throws -> ApplicationAnnouncementsProviderPayload {
        guard try await controller.isEnabled() else {
            // Nothing is announced with VoiceOver off; no stream is opened to say so.
            return ApplicationAnnouncementsProviderPayload(announcements: [], next: mark ?? ScreenReaderSpeechMark(0))
        }
        try await startForRead(reader, operation: ScreenReaderOperation.announcementsRead)
        let read = await reader.announcements(since: mark?.value)
        return ApplicationAnnouncementsProviderPayload(
            announcements: read.items.map(\.applicationAnnouncement),
            next: ScreenReaderSpeechMark(read.next)
        )
    }

    /// The signal that VoiceOver said something new or moved its cursor, from the reader's stream.
    static func speechChanges(
        controller: any IOSDeviceVoiceOverControlling,
        reader: any IOSDeviceVoiceOverSpeechReading
    ) async throws -> AsyncStream<Void> {
        guard try await controller.isEnabled() else {
            throw TrailError(code: .capabilityUnavailable, message: "VoiceOver is off: nothing to follow.")
        }
        try await startForRead(reader, operation: ScreenReaderOperation.speechRead)
        return await reader.changes()
    }

    static func utterances(_ phrases: [VoiceOverPhrase]) -> [ScreenReaderUtterance] {
        phrases.map(\.screenReaderUtterance)
    }

    /// A rotor change is spoken by VoiceOver straight to its synthesizer, without the text in its log, and the log's
    /// cursor has no rotor: the phone shows nothing of it, so such a command claims no effect rather than "nothing
    /// happened" (rotor speech stays out of the speech read).
    static func changesOnlyTheRotor(_ command: ScreenReaderCommand) -> Bool {
        command == .rotorNext || command == .rotorPrevious
    }

    /// The command's receipt, without the accessibility tree: the cursor keeps the label and bundle id VoiceOver
    /// logged, its frame normalized by the screen viewport read with the input (nil when that was unknown or the
    /// frame is not normalizable: the cursor then has no frame, the receipt never fails), and no `elementID`.
    static func payload(
        from reading: IOSDeviceScreenReaderReading,
        effectKnown: Bool = true
    ) -> ScreenReaderCommandProviderPayload {
        let cursor = reading.cursorAfter.map { cursor in
            ScreenReaderCursor(
                frame: normalizedFrame(of: cursor, in: reading.viewport),
                label: cursor.label,
                applicationID: cursor.bundleID
            )
        }
        return ScreenReaderCommandProviderPayload(
            path: reading.path,
            cursor: cursor,
            utterances: reading.utterances,
            // Without the cursor before the command the move is unknown: no effect claimed. Raw frames are compared:
            // no tree is needed to tell that the cursor moved.
            effect: reading.cursorBefore.flatMap { before in
                guard effectKnown || !reading.utterances.isEmpty else { return nil }
                return .observed(
                    focusMoved: reading.cursorAfter != nil && reading.cursorAfter?.frame != before.frame,
                    spoke: !reading.utterances.isEmpty
                )
            }
        )
    }

    private static func normalizedFrame(
        of cursor: VoiceOverCursor,
        in viewport: ScreenRect?
    ) -> NormalizedRect? {
        guard let viewport else { return nil }
        do {
            return try ScreenReaderCursorMatch.normalizedFrame(of: cursor.frame, in: viewport)
        } catch {
            IOSDeviceToolsLog.screenReader.debug(
                "VoiceOver cursor frame not normalizable",
                ["rect": .private(String(describing: cursor.frame)), "error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
    }

    static func cursor(_ cursor: VoiceOverCursor, in tree: AccessibilityTreePayload) -> ScreenReaderCursor {
        ScreenReaderCursorMatch.cursor(
            rect: cursor.frame,
            label: cursor.label,
            applicationID: cursor.bundleID,
            in: tree
        ) { error in
            IOSDeviceToolsLog.screenReader.debug(
                "VoiceOver cursor frame not normalizable",
                ["rect": .private(String(describing: cursor.frame)), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }

    // MARK: Receipt

    /// Opens the reader, sends the input and waits for what VoiceOver says. The reader is opened BEFORE the input,
    /// so the first command is heard; a reader that cannot open (or a cursor that cannot be read) never blocks the
    /// input: the receipt is then empty and its effect unknown.
    private static func send(
        path: ScreenReaderCommandPath,
        wait: Duration,
        quiet: Duration,
        reader: any IOSDeviceVoiceOverSpeechReading,
        send: () async throws -> Void
    ) async throws -> IOSDeviceScreenReaderSent {
        do {
            try await reader.start()
        } catch {
            if error is CancellationError { throw error }
            IOSDeviceToolsLog.screenReader.debug(
                "VoiceOver speech reader unavailable; the input is sent without a receipt",
                ["path": .private(path.rawValue), "error.type": .type(of: error), "error": .error(error)]
            )
            try await send()
            return IOSDeviceScreenReaderSent(path: path, wait: wait, quiet: quiet, reader: nil)
        }
        let since = await reader.speech(since: nil).next
        let cursorBefore = await reader.cursor()
        // Subscribed before the input: a signal it causes is never missed.
        let signals = await reader.changes()
        try await send()
        return IOSDeviceScreenReaderSent(
            path: path, wait: wait, quiet: quiet,
            reader: .init(reader: reader, since: since, cursorBefore: cursorBefore, signals: signals)
        )
    }

    /// Opens the reader for a read; its failure is a `capabilityUnavailable` that names the reason.
    private static func startForRead(_ reader: any IOSDeviceVoiceOverSpeechReading, operation: String) async throws {
        do {
            try await reader.start()
        } catch let failure as IOSDeviceVoiceOverSpeechFailure {
            throw readerUnavailable(failure, operation: operation)
        }
    }

    static func readerUnavailable(_ failure: IOSDeviceVoiceOverSpeechFailure, operation: String) -> TrailError {
        let reason: StaticString
        switch failure.reason {
        case .votNotRunning: reason = "voiceover_not_running"
        case .streamFailed: reason = "voiceover_log_stream_failed"
        case .formatUnknown: reason = "voiceover_log_format_unknown"
        }
        IOSDeviceToolsLog.screenReader.debug(
            "VoiceOver speech reader cannot read the device",
            ["operation": .private(operation), "reason": .public(reason), "failure": .private(failure.description)]
        )
        return TrailError(
            code: .capabilityUnavailable,
            message: failure.description,
            retryable: failure.reason != .formatUnknown,
            details: [
                .init(key: "reason", value: "\(reason)"),
                .init(key: "capability", value: ToolCapabilityID.screenReader.rawValue),
                .init(key: "operation", value: operation),
            ]
        )
    }

    static func mapInputFailure(
        _ failure: IOSDeviceInputFailure,
        operation: String,
        deviceID: DeviceID
    ) -> TrailError {
        IOSDeviceToolsLog.screenReader.debug(
            "screen reader HID gesture failed",
            [
                "device": .id(deviceID.rawValue),
                "operation": .private(operation),
                "failure": .private(failure.message),
            ]
        )
        let details: [TrailErrorDetail] = [
            .init(key: "deviceId", value: deviceID.rawValue),
            .init(key: "capability", value: ToolCapabilityID.screenReader.rawValue),
            .init(key: "operation", value: operation),
        ]
        switch failure {
        case .tunnelLost:
            return TrailError(
                code: .deviceNotReady,
                message: "The connection to the physical device was lost.",
                retryable: true,
                details: details + [.init(key: "reason", value: PhysicalDeviceDiagnostic.deviceDisconnected.rawValue)]
            )
        case .timeout:
            return TrailError(
                code: .actionOutcomeUnknown,
                message: "The screen reader gesture may have reached the device, but its acknowledgement was not received.",
                retryable: false,
                details: details
            ).generationIntact()
        case .unavailable:
            return TrailError(
                code: .capabilityUnavailable,
                message: "The physical device's input link failed; the device itself is still connected. Retry.",
                retryable: true,
                details: details + [.init(key: "reason", value: IOSDeviceFailureContainment.serviceLinkLostReason)]
            ).generationIntact()
        case let .rejected(message):
            return TrailError(
                code: .invalidArgument,
                message: message,
                details: details
            ).generationIntact()
        case let .other(message):
            return TrailError(
                code: .capabilityUnavailable,
                message: message,
                retryable: true,
                details: details + [.init(key: "reason", value: IOSDeviceFailureContainment.deviceRefusedReason)]
            ).generationIntact()
        }
    }

    private static func requireVoiceOverOn(controller: any IOSDeviceVoiceOverControlling) async throws {
        let enabled = try await controller.isEnabled()
        try ScreenReaderExpectation.on.check(ScreenReaderState(enabled: enabled, reader: .voiceOver))
    }

    private func runScreenReaderInputCall<Value: Sendable>(
        _ context: ToolSessionContext,
        operation: String,
        _ body: @escaping @Sendable (any IOSDeviceStateToolsConnection) async throws -> Value
    ) async throws -> Value {
        let deviceID = context.deviceID
        return try await IOSDeviceToolCall.run(
            context.access,
            as: (any IOSDeviceStateToolsConnection).self,
            map: { error in
                if let inputFailure = error as? IOSDeviceInputFailure {
                    return Self.mapInputFailure(inputFailure, operation: operation, deviceID: deviceID)
                }
                return IOSDeviceStateToolsErrors.map(
                    error,
                    capability: .screenReader,
                    operation: operation,
                    missing: .osVersion,
                    deviceID: deviceID,
                    kind: .change
                )
            },
            body
        )
    }

    static func pointMoveUnsupportedOnIOS26() -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "iOS 26 does not let the host focus a point with VoiceOver on: Trail's touches reach the app, not VoiceOver. Move the cursor with screen-reader do next/previous (or first/last).",
            details: [
                .init(key: "reason", value: PhysicalDeviceDiagnostic.physicalUnsupported.rawValue),
                .init(key: "capability", value: ToolCapabilityID.screenReader.rawValue),
                .init(key: "operation", value: ScreenReaderOperation.cursorMove),
            ]
        )
    }

    static func screenReaderUnsupported(_ operation: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "A physical iPhone offers no channel for this screen reader operation.",
            details: [
                .init(key: "reason", value: PhysicalDeviceDiagnostic.physicalUnsupported.rawValue),
                .init(key: "capability", value: ToolCapabilityID.screenReader.rawValue),
                .init(key: "operation", value: operation),
            ]
        )
    }
}

/// The two things the provider needs of VoiceOver: a seam so its steps are tested without CoreDevice.
protocol IOSDeviceVoiceOverControlling: Sendable {
    func isEnabled() async throws -> Bool
    func setEnabled(_ enabled: Bool) async throws
}

/// Production: VoiceOver through the device's configuration actions, over the connection's device services.
struct IOSDeviceVoiceOverActions: IOSDeviceVoiceOverControlling {
    let connection: any IOSDeviceStateToolsConnection

    /// An explicit read of the device (a `state` request, the check before a command, the confirmation after a
    /// switch); it also feeds the observation, so what the observation holds never lags what Trail just saw.
    func isEnabled() async throws -> Bool {
        let observation = IOSDeviceVoiceOverObservation.attached(to: connection)
        // The channel first: a toggle after this read is then pushed, never missed.
        await observation.watch()
        let enabled = try await IOSDeviceConfigurationActions.voiceOverEnabled(try connection.deviceServices())
        observation.record(enabled)
        return enabled
    }

    func setEnabled(_ enabled: Bool) async throws {
        try await IOSDeviceConfigurationActions.setVoiceOver(enabled, try connection.deviceServices())
        IOSDeviceVoiceOverObservation.attached(to: connection).record(enabled)
    }
}

/// Sends one VoiceOver key chord; a seam so the provider's steps are tested without a device.
protocol IOSDeviceKeyChordSending: Sendable {
    func sendKeyChord(_ usages: [UInt16]) async throws
}

private struct ConnectionKeyChordSender: IOSDeviceKeyChordSending {
    let connection: any IOSDeviceStateToolsConnection

    func sendKeyChord(_ usages: [UInt16]) async throws {
        try await connection.sendKeyChord(usages)
    }
}

private struct ConnectionMultiTouchSender: IOSDeviceMultiTouchSending {
    let connection: any IOSDeviceStateToolsConnection

    func sendTouchContacts(_ contacts: [IOSDeviceTouchContact]) async throws {
        try await connection.sendTouchContacts(contacts)
    }
}

/// How long a command's receipt waits for VoiceOver: it speaks ~100-250 ms after the cursor moves, and an activation
/// that navigates leaves the cursor empty for up to ~1.5 s before the new screen speaks.
struct IOSDeviceScreenReaderTiming: Sendable {
    let quiet: Duration
    let wait: Duration
    let navigatingWait: Duration

    static let standard = IOSDeviceScreenReaderTiming(
        quiet: .milliseconds(300), wait: .milliseconds(1_500), navigatingWait: .milliseconds(3_000)
    )
}

/// An input VoiceOver has been sent, and the wait for what it says after it. The wait runs after the device's order
/// is released, so the next input can interrupt the speech as a person's would.
struct IOSDeviceScreenReaderSent: Sendable {
    struct Watch: Sendable {
        let reader: any IOSDeviceVoiceOverSpeechReading
        let since: UInt64
        let cursorBefore: VoiceOverCursor?
        let signals: AsyncStream<Void>
    }

    let path: ScreenReaderCommandPath
    let wait: Duration
    let quiet: Duration
    /// Nil when the speech reader could not open: the input went without a receipt.
    let reader: Watch?

    func observe() async throws -> IOSDeviceScreenReaderReading {
        guard let watch = reader else {
            return IOSDeviceScreenReaderReading(path: path, utterances: [], cursorBefore: nil, cursorAfter: nil)
        }
        let phrases = try await VoiceOverReceiptWait.awaitSpeech(
            since: watch.since, wait: wait, quiet: quiet, reader: watch.reader, signals: watch.signals
        )
        return IOSDeviceScreenReaderReading(
            path: path,
            utterances: IOSDeviceToolsProvider.utterances(phrases),
            cursorBefore: watch.cursorBefore,
            cursorAfter: await watch.reader.cursor()
        )
    }
}

/// What a command or point move saw of VoiceOver, plus the screen viewport (points, as the interface is turned) the
/// cursor's frame is normalized by. No accessibility tree is read for it.
struct IOSDeviceScreenReaderReading: Sendable {
    let path: ScreenReaderCommandPath
    let utterances: [ScreenReaderUtterance]
    let cursorBefore: VoiceOverCursor?
    let cursorAfter: VoiceOverCursor?
    /// Nil when the connection does not know it: the receipt's cursor then has no frame.
    var viewport: ScreenRect?

    init(
        path: ScreenReaderCommandPath,
        utterances: [ScreenReaderUtterance],
        cursorBefore: VoiceOverCursor?,
        cursorAfter: VoiceOverCursor?,
        viewport: ScreenRect? = nil
    ) {
        self.path = path
        self.utterances = utterances
        self.cursorBefore = cursorBefore
        self.cursorAfter = cursorAfter
        self.viewport = viewport
    }

    /// The same reading with the connection's current screen viewport; read only when there is a cursor to place.
    func withViewport(_ connection: any IOSDeviceStateToolsConnection) async -> IOSDeviceScreenReaderReading {
        guard cursorAfter != nil else { return self }
        var copy = self
        copy.viewport = await connection.screenViewportInPoints()
        return copy
    }
}

/// The reader of VoiceOver's speech, app announcements and cursor: a seam so the receipt is tested without a device
/// (`IOSDeviceVoiceOverSpeech` in production).
protocol IOSDeviceVoiceOverSpeechReading: VoiceOverSpeechReading {
    func start() async throws
    func announcements(since mark: UInt64?) async -> (items: [VoiceOverAnnouncement], next: UInt64)
    func cursor() async -> VoiceOverCursor?
    func changes() async -> AsyncStream<Void>
}

extension IOSDeviceVoiceOverSpeech: IOSDeviceVoiceOverSpeechReading {}

extension IOSDeviceToolsProvider: ScreenReaderSpeechChangeObserving {
    /// The reader's signal (a new phrase or cursor, and the stream's end), so the speech and cursor topics read on a
    /// signal, not on a timer. With VoiceOver off there is nothing to follow.
    public func screenReaderSpeechChanges(for context: ToolSessionContext) async throws -> AsyncStream<Void> {
        try requireIOSDevice(context)
        return try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .screenReader,
            operation: ScreenReaderOperation.speechRead,
            missing: .osVersion,
            kind: .read
        ) { connection in
            try await Self.speechChanges(
                controller: IOSDeviceVoiceOverActions(connection: connection),
                reader: IOSDeviceVoiceOverSpeech.attached(to: connection)
            )
        }
    }
}

extension IOSDeviceStateCapabilities {
    /// `state`, `enable`, `disable`, all 16 commands, `cursorRead`, `speechRead` and `announcementsRead` (from
    /// VoiceOver's log) are ready; `cursorMove` is ready only where VoiceOver reads host touches (iOS 27+); the speech
    /// stream has no channel on a physical iPhone.
    static func screenReader(voiceOverReadsHostTouch: Bool = true) -> ToolCapabilityAvailability {
        let unsupported = PhysicalDeviceDiagnostic.physicalUnsupported.diagnostic(
            fields: [.init(key: "capability", value: ToolCapabilityID.screenReader.rawValue)]
        )
        let ready = [
            ScreenReaderOperation.state,
            ScreenReaderOperation.enable,
            ScreenReaderOperation.disable,
            ScreenReaderOperation.cursorRead,
            ScreenReaderOperation.speechRead,
            ScreenReaderOperation.announcementsRead,
        ] + (voiceOverReadsHostTouch ? [ScreenReaderOperation.cursorMove] : [])
            + ScreenReaderCommand.allCases.map(ScreenReaderOperation.command)
        let missing = (voiceOverReadsHostTouch ? [] : [ScreenReaderOperation.cursorMove]) + [
            ScreenReaderOperation.speechStream,
        ]
        return ToolCapabilityAvailability(
            id: .screenReader,
            status: .degraded,
            operations: ready.map { ToolOperationAvailability(id: $0, status: .ready) }
                + missing.map { ToolOperationAvailability(id: $0, status: .unavailable, diagnostic: unsupported) },
            diagnostic: unsupported
        )
    }
}
