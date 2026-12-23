import Foundation
import TrailAndroidShared
import TrailRuntime
import TrailTools

/// TalkBack on Android: settings over ADB, the command family through the
/// AVD's hardware keyboard on the emulator, cursor moves by a finger through the host input.
/// What the family runs as on Android. Scroll is two fingers on the host input:
/// TalkBack has no default shortcut for it, and the gesture is internal to the command.
package enum TalkBackCommandPath: Sendable {
    case shortcut(AndroidTalkBackShortcut)
    case twoFingerSwipe(from: NormalizedPoint, to: NormalizedPoint)
    /// The system Back key: the Enhanced keymap has no escape chord, and TalkBack keeps Escape.
    case systemBack
}

package enum TalkBackFeedback: Equatable {
    case speaking, ended(UInt64), followedByAnotherGroup
}

package extension AndroidToolsBacking {

    static func talkBackPath(
        for command: ScreenReaderCommand,
        keymap: AndroidTalkBackKeymap = .standard
    ) throws -> TalkBackCommandPath {
        let enhanced = keymap == .enhanced
        switch command {
        case .next: return .shortcut(enhanced ? .enhancedNext : .next)
        case .previous: return .shortcut(enhanced ? .enhancedPrevious : .previous)
        case .first: return .shortcut(enhanced ? .enhancedFirst : .first)
        case .last: return .shortcut(enhanced ? .enhancedLast : .last)
        case .activate: return .shortcut(enhanced ? .enhancedActivate : .activate)
        case .longPress: return .shortcut(enhanced ? .enhancedLongPress : .longPress)
        case .rotorNext: return .shortcut(enhanced ? .enhancedReadingControlNext : .readingControlNext)
        case .rotorPrevious: return .shortcut(enhanced ? .enhancedReadingControlPrevious : .readingControlPrevious)
        case .rotorDown: return .shortcut(enhanced ? .enhancedReadingControlItemNext : .readingControlItemNext)
        case .rotorUp: return .shortcut(enhanced ? .enhancedReadingControlItemPrevious : .readingControlItemPrevious)
        case .escape: return enhanced ? .systemBack : .shortcut(.back)
        case .magicTap: return .shortcut(enhanced ? .enhancedMagicTap : .magicTap)
        // Content follows the fingers: "scroll down" (see what is below) moves them up.
        case .scrollDown: return try .twoFingerSwipe(from: .init(x: 0.5, y: 0.7), to: .init(x: 0.5, y: 0.3))
        case .scrollUp: return try .twoFingerSwipe(from: .init(x: 0.5, y: 0.3), to: .init(x: 0.5, y: 0.7))
        case .scrollRight: return try .twoFingerSwipe(from: .init(x: 0.75, y: 0.5), to: .init(x: 0.25, y: 0.5))
        case .scrollLeft: return try .twoFingerSwipe(from: .init(x: 0.25, y: 0.5), to: .init(x: 0.75, y: 0.5))
        }
    }

    /// TalkBack's own focus and speech after a shortcut (measured 40–67 ms to focus, ~150 ms to
    /// speech) leave the screen settled for the next read.
    static var talkBackSettleNanoseconds: UInt64 { 120_000_000 }
    /// TalkBack binds a moment after its settings change.
    static var talkBackBindTimeoutNanoseconds: UInt64 { 8_000_000_000 }

    func screenReaderOperations(installed: Bool) -> ToolCapabilityAvailability {
        guard installed else {
            let diagnostic = SafeDiagnostic(
                code: "talkback_not_installed",
                message: Self.talkBackMissingMessage
            )
            return ToolCapabilityAvailability(
                id: .screenReader,
                status: .unavailable,
                operations: Self.screenReaderOperationIDs.map {
                    ToolOperationAvailability(id: $0, status: .unavailable, diagnostic: diagnostic)
                },
                diagnostic: diagnostic
            )
        }
        // The stream rides the Desktop's persistent channel; until then reads poll by mark.
        let pending = SafeDiagnostic(
            code: "screen_reader_stream_pending",
            message: "The speech stream is not available yet; read speech by mark."
        )
        let ready = Self.screenReaderOperationIDs.filter { $0 != ScreenReaderOperation.speechStream }
        return ToolCapabilityAvailability(
            id: .screenReader,
            status: .degraded,
            operations: ready.map { ToolOperationAvailability(id: $0, status: .ready) }
                + [ToolOperationAvailability(id: ScreenReaderOperation.speechStream, status: .unavailable, diagnostic: pending)],
            diagnostic: pending
        )
    }

    /// What to install and how, for an emulator image and for a phone.
    static var talkBackMissingMessage: String {
        "This Android device has no TalkBack (neither Google's nor Samsung's). On an emulator, use a "
            + "Google APIs or Google Play system image; on a phone, install Android Accessibility Suite "
            + "from Google Play."
    }

    static var screenReaderOperationIDs: [String] {
        [ScreenReaderOperation.state, ScreenReaderOperation.enable, ScreenReaderOperation.disable,
         ScreenReaderOperation.cursorRead, ScreenReaderOperation.cursorMove, ScreenReaderOperation.speechRead,
         ScreenReaderOperation.speechStream, ScreenReaderOperation.announcementsRead,
         ScreenReaderOperation.speechRateSet]
            + ScreenReaderCommand.allCases.map(ScreenReaderOperation.command)
    }

    func screenReaderState(for context: ToolSessionContext) async throws -> ScreenReaderState {
        try validate(context)
        let observation = try await withTalkBack(context) { try await $0.talkBackObservationNow() }
        return try Self.requireInstalled(observation)
    }

    /// TalkBack's rate as a multiple of the normal rate, read from Android's own setting,
    /// which TalkBack passes with every phrase. Its range and 0.1 step are Android's slider's.
    static func speechRate(fromSetting rate: Int) -> ScreenReaderSpeechRate {
        ScreenReaderSpeechRate(
            value: Double(rate) / Double(AndroidSpeechRateSetting.normal),
            scale: .multiplier,
            minimum: Double(AndroidSpeechRateSetting.minimum) / Double(AndroidSpeechRateSetting.normal),
            maximum: Double(AndroidSpeechRateSetting.maximum) / Double(AndroidSpeechRateSetting.normal),
            step: 0.1,
            defaultValue: 1
        )
    }

    func screenReaderSpeechRate(for context: ToolSessionContext) async throws -> ScreenReaderSpeechRate? {
        try validate(context)
        let rate = try await withTalkBack(context) { try await $0.speechRateSetting() }
        return Self.speechRate(fromSetting: rate)
    }

    func setScreenReaderSpeechRate(
        _ value: Double,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderSpeechRate {
        try validate(context)
        let rate = try await withTalkBack(context) { connection in
            try await connection.setSpeechRateSetting(Int((value * Double(AndroidSpeechRateSetting.normal)).rounded()))
            return try await connection.speechRateSetting()
        }
        return Self.speechRate(fromSetting: rate)
    }

    func setScreenReaderEnabled(
        _ enabled: Bool,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderState {
        try validate(context)
        let store = screenReaderRestoreStore
        let deviceID = context.deviceID
        return try await withTalkBack(context) { connection in
            let observation = try await connection.talkBackObservationNow()
            let state = try Self.requireInstalled(observation)
            if observation.enabled == enabled {
                return state
            }
            if enabled {
                // The build the device already has (Samsung's on a Samsung); never one to install.
                guard let variant = observation.preferredVariant else { return state }
                let current = try await connection.talkBackSettings().withoutTrailClientFlag()
                // Recorded before the change: a daemon that dies with TalkBack on restores it on the
                // next acquisition.
                try await store.preserveIfAbsent(current, for: deviceID)
                try await connection.prepareTalkBack(variant)
                try await connection.applyTalkBackSettings(current.enablingTalkBack(variant))
            } else if let original = try await store.take(for: deviceID) {
                try await connection.applyTalkBackSettings(original)
            } else {
                // TalkBack was on before Trail: turning it off is still what was asked.
                try await connection.applyTalkBackSettings(try await connection.talkBackSettings().disablingTalkBack())
            }
            return try await Self.awaitTalkBack(enabled: enabled, connection: connection)
        }
    }

    func performScreenReaderCommand(
        _ command: ScreenReaderCommand,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderCommandDispatch {
        try validate(context)
        _ = try Self.talkBackPath(for: command)
        let before = try await journal(since: nil, for: context)
        let path = try await withTalkBack(context) { connection in
            let observation = try await Self.requireTalkBackOn(connection)
            let path = try Self.talkBackPath(for: command, keymap: try await Self.keymap(observation, connection))
            switch path {
            case let .shortcut(shortcut):
                try await connection.sendTalkBackShortcut(shortcut)
            case let .twoFingerSwipe(from, to):
                try await connection.talkBackTwoFingerSwipe(from: from, to: to)
            case .systemBack:
                try await connection.sendSystemBack()
            }
            return path
        }
        let reported: ScreenReaderCommandPath = switch path {
        case .shortcut, .systemBack: .keyboard
        case .twoFingerSwipe: .gesture
        }
        return ScreenReaderCommandDispatch { [self] in
            // Part of the receipt, not of sending: the next command does not wait for it.
            try await Task.sleep(nanoseconds: Self.talkBackSettleNanoseconds)
            let payload = try await Self.afterTalkBackDispatch {
                try await receipt(path: reported, since: before, silence: Self.speechWait(for: command), for: context)
            }
            guard case .systemBack = path else { return payload }
            // Back is the system's: it changes the screen, not necessarily the reader's focus or
            // speech, so what the reader did says nothing about whether it worked.
            return ScreenReaderCommandProviderPayload(
                path: payload.path, cursor: payload.cursor, utterances: payload.utterances, effect: nil
            )
        }
    }


    func moveScreenReaderCursor(
        to target: ScreenReaderCursorTarget,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderCommandDispatch {
        try validate(context)
        let point: NormalizedPoint = switch target {
        case let .point(point): point
        case let .element(id): try ScreenReaderCursorMatch.activationPoint(ofElement: id, in: try await accessibilityTree(for: context))
        }
        let before = try await journal(since: nil, for: context)
        let move = try await withTalkBack(context) { connection in
            try await Self.requireTalkBackOn(connection)
            // A finger on the element is what a person does: TalkBack focuses what is under it
            // (or, on a phone, the Runner puts the accessibility focus there).
            return try await connection.talkBackMoveCursor(to: point)
        }
        let path: ScreenReaderCommandPath
        switch move {
        case .finger:
            path = .gesture
        case .accessibilityFocus(focused: true):
            path = .accessibilityAction
        case .accessibilityFocus(focused: false):
            throw TrailError(
                code: .targetNotFound,
                message: "Nothing the screen reader focuses is at that point.",
                details: [.init(key: "x", value: String(point.x)), .init(key: "y", value: String(point.y))]
            )
        }
        return ScreenReaderCommandDispatch { [self] in
            try await Task.sleep(nanoseconds: Self.talkBackSettleNanoseconds)
            return try await Self.afterTalkBackDispatch {
                try await receipt(path: path, since: before, for: context)
            }
        }
    }

    /// Only feedback reads belong here. A timeout before dispatch can be retried, but
    /// replaying a command after its speech or cursor read timed out can act twice.
    static func afterTalkBackDispatch(
        _ feedback: () async throws -> ScreenReaderCommandProviderPayload
    ) async throws -> ScreenReaderCommandProviderPayload {
        do {
            return try await feedback()
        } catch let error as TrailError where error.code == .timeout {
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "The TalkBack command was sent, but its result could not be confirmed.",
                details: error.details,
                causes: [error.code] + error.causes
            )
        }
    }

    func screenReaderCursor(for context: ToolSessionContext) async throws -> ScreenReaderCursor? {
        try validate(context)
        let events = try await journal(since: nil, for: context)
        return try await cursor(from: events.focus, for: context)
    }

    func screenReaderSpeech(
        since mark: ScreenReaderSpeechMark?,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderSpeechProviderPayload {
        try validate(context)
        let events = try await journal(since: mark?.value, for: context)
        return ScreenReaderSpeechProviderPayload(
            utterances: Self.utterances(events.entries),
            next: ScreenReaderSpeechMark(events.next)
        )
    }

    func applicationAnnouncements(
        since mark: ScreenReaderSpeechMark?,
        for context: ToolSessionContext
    ) async throws -> ApplicationAnnouncementsProviderPayload {
        try validate(context)
        let events = try await journal(since: mark?.value, for: context)
        return ApplicationAnnouncementsProviderPayload(
            announcements: Self.announcements(events.entries),
            next: ScreenReaderSpeechMark(events.next)
        )
    }

    // MARK: - Journal

    private func journal(since: UInt64?, for context: ToolSessionContext) async throws -> AndroidRunnerScreenReaderEvents {
        try await context.access.withPlatformConnection(as: (any AndroidRunnerScreenReaderConnection).self) {
            try await $0.screenReaderEvents(since: since)
        }
    }

    /// What the command produced: the speech since `before` and the cursor after it, and whether
    /// either changed (a shortcut or gesture TalkBack never received changes neither).
    private func receipt(
        path: ScreenReaderCommandPath,
        since before: AndroidRunnerScreenReaderEvents,
        silence: Duration = Self.talkBackSpeechWait,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderCommandProviderPayload {
        let since = before.next
        // The receipt is the first piece of feedback the command caused, whole: TalkBack sends
        // its phrases (name, then role) one after the other with one group id, each when the
        // last ended. Done when its last phrase ended (completed or cut) and no phrase of the
        // same group followed within a 500 ms hand-over beat (TalkBack sends the next phrase
        // ~300 ms after the last ended). Its hint is another piece, left to `read speech`. At
        // most 6 s; `silence` when nothing was said at all (longer for a command that opens a
        // screen: TalkBack speaks the new screen after its transition).
        var events = try await journal(since: since, for: context)
        let clock = ContinuousClock()
        let started = clock.now
        var endedAt: ContinuousClock.Instant?
        var lastMark: UInt64?
        waitForFeedback: while clock.now - started < .milliseconds(6_000) {
            let spoken = Self.spokenUtterances(events.entries)
            if spoken.isEmpty {
                if clock.now - started >= silence { break }
            } else {
                switch Self.feedback(spoken) {
                case .followedByAnotherGroup:
                    break waitForFeedback
                case let .ended(mark):
                    if mark != lastMark || endedAt == nil {
                        lastMark = mark
                        endedAt = clock.now
                    }
                    if let endedAt, clock.now - endedAt >= .milliseconds(500) { break waitForFeedback }
                case .speaking:
                    endedAt = nil
                }
            }
            try await Task.sleep(nanoseconds: 60_000_000)
            events = try await journal(since: since, for: context)
        }
        let utterances = Self.utterances(events.entries)
        let cursor = try await cursor(from: events.focus, for: context)
        return ScreenReaderCommandProviderPayload(
            path: path,
            cursor: cursor,
            utterances: utterances,
            effect: Self.effect(
                focusBefore: before.focus,
                focusAfter: cursor == nil ? nil : events.focus,
                screenChanged: events.entries.contains { $0.kind == ApplicationAnnouncementKind.screenChanged.rawValue },
                utterances: utterances
            )
        )
    }

    /// An earlier hint may enter the journal after the command starts and be cut off by the
    /// new feedback. A cut group does not complete the receipt while its replacement is playing.
    static func feedback(_ spoken: [AndroidRunnerScreenReaderEvents.Entry]) -> TalkBackFeedback {
        var remaining = spoken[...]
        while let first = remaining.first {
            let phrases = remaining.prefix { $0.mark == first.mark || (first.group != nil && $0.group == first.group) }
            guard let last = phrases.last, phrases.allSatisfy({ $0.interrupted != nil }) else { return .speaking }
            remaining = remaining.dropFirst(phrases.count)
            if remaining.isEmpty { return .ended(last.mark) }
            if last.interrupted == false { return .followedByAnotherGroup }
        }
        return .speaking
    }

    /// How long a receipt waits for the first phrase: 1 s, 3 s for a command that may open a
    /// screen (the same split as VoiceOver's receipts on iOS).
    static var talkBackSpeechWait: Duration { .milliseconds(1_000) }
    static var talkBackNavigatingSpeechWait: Duration { .milliseconds(3_000) }

    static func speechWait(for command: ScreenReaderCommand) -> Duration {
        switch command {
        case .activate, .longPress, .escape, .magicTap: talkBackNavigatingSpeechWait
        default: talkBackSpeechWait
        }
    }

    /// The focus moved when the runner reports another focused element: other bounds, view id or
    /// app. Text is left out: an element whose text changes (a toggled checkbox) is the same one.
    static func effect(
        focusBefore: AndroidRunnerScreenReaderEvents.Focus?,
        focusAfter: AndroidRunnerScreenReaderEvents.Focus?,
        screenChanged: Bool = false,
        utterances: [ScreenReaderUtterance]
    ) -> ScreenReaderCommandEffect {
        func place(_ focus: AndroidRunnerScreenReaderEvents.Focus?) -> [String?]? {
            focus.map { ["\($0.left),\($0.top),\($0.right),\($0.bottom)", $0.viewID, $0.packageName] }
        }
        let after = place(focusAfter)
        return .observed(
            focusMoved: after != nil && after != place(focusBefore),
            screenChanged: screenChanged,
            spoke: !utterances.isEmpty
        )
    }

    /// The focused element, matched to the accessibility tree by its bounds so its id is the
    /// tree's own. Without a match the id is left out; the Trail never guesses by text.
    private func cursor(
        from focus: AndroidRunnerScreenReaderEvents.Focus?,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderCursor? {
        guard let focus else { return nil }
        let tree = try await accessibilityTree(for: context)
        return Self.cursor(from: focus, in: tree)
    }

    static func cursor(
        from focus: AndroidRunnerScreenReaderEvents.Focus,
        in tree: AccessibilityTreePayload
    ) -> ScreenReaderCursor? {
        // The journal can outlive the window that reported focus. A dialog may belong to
        // a different package than the foreground app, so check the visible owners too.
        if let owner = focus.packageName, let application = tree.applicationID, owner != application,
           !tree.nodes.contains(where: { $0.applicationID == owner }) {
            return nil
        }
        let scale = tree.geometry.scale > 0 ? tree.geometry.scale : 1
        let rect = (
            x: Double(focus.left) / scale, y: Double(focus.top) / scale,
            width: Double(focus.right - focus.left) / scale, height: Double(focus.bottom - focus.top) / scale
        )
        let node = tree.nodes.last { node in
            if let owner = focus.packageName, let package = node.applicationID, owner != package { return false }
            guard let frame = node.frameInScreenPoints else { return false }
            return abs(frame.x - rect.x) <= 1 && abs(frame.y - rect.y) <= 1
                && abs(frame.width - rect.width) <= 1 && abs(frame.height - rect.height) <= 1
        }
        let viewport = tree.geometry.viewportInScreenPoints
        var frame: NormalizedRect?
        if viewport.width > 0, viewport.height > 0 {
            func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }
            let x = clamp((rect.x - viewport.x) / viewport.width)
            let y = clamp((rect.y - viewport.y) / viewport.height)
            frame = try? NormalizedRect(
                x: x, y: y,
                width: min(clamp(rect.width / viewport.width), 1 - x),
                height: min(clamp(rect.height / viewport.height), 1 - y)
            )
        }
        return ScreenReaderCursor(
            elementID: node.map { "e\($0.index)" },
            frame: frame,
            label: focus.text ?? node?.label,
            applicationID: focus.packageName
        )
    }

    /// TalkBack sends pauses as empty phrases; they are not speech.
    static func spokenUtterances(
        _ entries: [AndroidRunnerScreenReaderEvents.Entry]
    ) -> [AndroidRunnerScreenReaderEvents.Entry] {
        entries.filter { $0.kind == "utterance" && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// TalkBack can queue a request before the device voice begins playback, or drop it while queued.
    static func utterances(_ entries: [AndroidRunnerScreenReaderEvents.Entry]) -> [ScreenReaderUtterance] {
        spokenUtterances(entries).map { entry in
            let time = Date(timeIntervalSince1970: Double(entry.timeMs) / 1_000)
            return ScreenReaderUtterance(
                text: entry.text,
                timestamp: time,
                mark: ScreenReaderSpeechMark(entry.mark),
                group: entry.group,
                interrupted: entry.interrupted,
                startedAt: entry.startTimeMs.map { Date(timeIntervalSince1970: Double($0) / 1_000) },
                endedAt: entry.endTimeMs.map { Date(timeIntervalSince1970: Double($0) / 1_000) }
            )
        }
    }

    static func announcements(_ entries: [AndroidRunnerScreenReaderEvents.Entry]) -> [ApplicationAnnouncement] {
        entries.compactMap { entry in
            guard let kind = ApplicationAnnouncementKind(rawValue: entry.kind) else { return nil }
            return ApplicationAnnouncement(
                text: entry.text,
                kind: kind,
                priority: entry.priority.flatMap(ApplicationAnnouncementPriority.init(rawValue:)),
                applicationID: entry.packageName,
                timestamp: Date(timeIntervalSince1970: Double(entry.timeMs) / 1_000),
                mark: ScreenReaderSpeechMark(entry.mark)
            )
        }
    }

    // MARK: - Support

    private func withTalkBack<Result: Sendable>(
        _ context: ToolSessionContext,
        _ body: @escaping @Sendable (any AndroidScreenReaderConnection) async throws -> Result
    ) async throws -> Result {
        try await context.access.withPlatformConnection(as: (any AndroidScreenReaderConnection).self, body)
    }

    private static func requireInstalled(_ observation: AndroidTalkBackObservation) throws -> ScreenReaderState {
        guard let state = observation.state else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: Self.talkBackMissingMessage,
                details: [.init(key: "capability", value: ToolCapabilityID.screenReader.rawValue),
                          .init(key: "reason", value: "talkback_not_installed")]
            )
        }
        return state
    }

    @discardableResult
    private static func requireTalkBackOn(
        _ connection: any AndroidScreenReaderConnection
    ) async throws -> AndroidTalkBackObservation {
        let observation = try await connection.talkBackObservationForCommand()
        let state = try requireInstalled(observation)
        try ScreenReaderExpectation.on.check(state)
        return observation
    }

    /// The keymap of the TalkBack that is on, from its installed version.
    private static func keymap(
        _ observation: AndroidTalkBackObservation,
        _ connection: any AndroidScreenReaderConnection
    ) async throws -> AndroidTalkBackKeymap {
        guard let variant = observation.enabledVariant else { return .standard }
        return AndroidTalkBackKeymap(versionName: try await connection.talkBackVersionName(variant))
    }

    private static func awaitTalkBack(
        enabled: Bool,
        connection: any AndroidScreenReaderConnection
    ) async throws -> ScreenReaderState {
        let clock = ContinuousClock()
        let deadline = clock.now + .nanoseconds(Int64(talkBackBindTimeoutNanoseconds))
        var observation = try await connection.talkBackObservationNow()
        // Enabled means TalkBack bound and explores by touch; off means both are gone.
        while observation.enabled != enabled || observation.exploresTouch != enabled {
            guard clock.now < deadline else {
                return ScreenReaderState(
                    enabled: observation.enabled && observation.exploresTouch,
                    reader: .talkBack,
                    variant: observation.preferredVariant?.id,
                    installedVariants: observation.installedVariants.map(\.id)
                )
            }
            try await Task.sleep(nanoseconds: 200_000_000)
            observation = try await connection.talkBackObservationNow()
        }
        return try requireInstalled(observation)
    }
}

/// What Trail changed to turn TalkBack on, per device, kept until it turns TalkBack off again.
/// `persistence` writes it to the data home so a daemon that dies with TalkBack on restores it
/// on the next acquisition.
package actor AndroidScreenReaderRestoreStore {
    private var originals: [DeviceID: AndroidTalkBackSettings] = [:]
    private let persistence: (any AndroidScreenReaderRestorePersisting)?

    package init(persistence: (any AndroidScreenReaderRestorePersisting)? = nil) {
        self.persistence = persistence
    }

    func preserveIfAbsent(_ settings: AndroidTalkBackSettings, for deviceID: DeviceID) async throws {
        if originals[deviceID] == nil, var persisted = try await persistence?.load(deviceID) {
            // A record an earlier daemon left (its restore failed): still the state before Trail,
            // now this daemon's to put back. One saved without a volume takes the one read now,
            // which that daemon never changed.
            if persisted.speechVolume == nil { persisted.speechVolume = settings.speechVolume }
            originals[deviceID] = persisted
            try await persistence?.save(persisted, for: deviceID)
        }
        guard originals[deviceID] == nil else { return }
        originals[deviceID] = settings
        try await persistence?.save(settings, for: deviceID)
    }

    func take(for deviceID: DeviceID) async throws -> AndroidTalkBackSettings? {
        var original = originals.removeValue(forKey: deviceID)
        if original == nil {
            original = try await persistence?.load(deviceID)
        }
        try await persistence?.remove(deviceID)
        return original
    }
}

package protocol AndroidScreenReaderRestorePersisting: Sendable {
    func load(_ deviceID: DeviceID) async throws -> AndroidTalkBackSettings?
    func save(_ settings: AndroidTalkBackSettings, for deviceID: DeviceID) async throws
    func remove(_ deviceID: DeviceID) async throws
}

/// The adapter's restore files: a record saved here belongs to this daemon process, so the next
/// acquisition by another one restores it and this one's shutdown does.
package struct AndroidScreenReaderRestoreFiles: AndroidScreenReaderRestorePersisting {
    let files: AndroidTalkBackRestoreFiles

    package init(files: AndroidTalkBackRestoreFiles) {
        self.files = files
    }

    package func load(_ deviceID: DeviceID) async throws -> AndroidTalkBackSettings? {
        try files.load(deviceID)?.settings
    }

    package func save(_ settings: AndroidTalkBackSettings, for deviceID: DeviceID) async throws {
        try files.save(AndroidTalkBackRestoreRecord(settings: settings), for: deviceID)
    }

    package func remove(_ deviceID: DeviceID) async throws {
        try files.remove(deviceID)
    }
}

package extension AndroidToolsBacking {
    /// The Runner's journal push (`runner.screen-reader.changed`): TalkBack spoke,
    /// an app announced, a live region or the reader's focus moved. Ends with the Runner
    /// generation. Opened as a Session signal (`DeviceScreenReaderSpeechChangeObserving`), never
    /// as a platform operation: a cancelled or failed open must not retire the Session.
    func screenReaderSpeechChanges(for context: ToolSessionContext) async throws -> AsyncStream<Void> {
        try validate(context)
        return try await context.access.observeScreenReaderSpeechChanges()
    }
}
