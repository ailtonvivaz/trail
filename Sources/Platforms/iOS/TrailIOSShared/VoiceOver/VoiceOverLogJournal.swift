import CoreGraphics
import Foundation
import TrailLogging

/// Where one speech request came from, from the order of the `vot` log (never from comparing texts).
public enum VoiceOverOrigin: Sendable, Equatable {
    /// VoiceOver spoke the element its cursor moved to.
    case element
    /// An app announcement note arrived just before the speech.
    case announcement
    /// Anything else: rotor, scroll position, alerts.
    case system
}

/// One phrase VoiceOver said. One utterance is several phrases that share a `request`.
public struct VoiceOverPhrase: Sendable, Equatable {
    public let text: String
    public let time: Date
    public let mark: UInt64
    /// The journal's own sequence number of the speech request (the device's `req:[0x…]` address is reused).
    public let request: UInt64
    /// Shared by every phrase of one request.
    public let origin: VoiceOverOrigin
    /// When the voice began saying the request; nil until it does, or when it was dropped first.
    public let startedAt: Date?
    /// When the voice stopped saying the request; nil while it is said, or when it never began.
    public let endedAt: Date?
    /// True when the voice was cut short or the request dropped before it began; false when said to
    /// its end; nil while unknown.
    public let interrupted: Bool?

    public init(
        text: String,
        time: Date,
        mark: UInt64,
        request: UInt64,
        origin: VoiceOverOrigin = .system,
        startedAt: Date? = nil,
        endedAt: Date? = nil,
        interrupted: Bool? = nil
    ) {
        self.text = text
        self.time = time
        self.mark = mark
        self.request = request
        self.origin = origin
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.interrupted = interrupted
    }

    func with(
        origin: VoiceOverOrigin? = nil,
        startedAt: Date? = nil,
        endedAt: Date? = nil,
        interrupted: Bool? = nil
    ) -> VoiceOverPhrase {
        VoiceOverPhrase(
            text: text,
            time: time,
            mark: mark,
            request: request,
            origin: origin ?? self.origin,
            startedAt: startedAt ?? self.startedAt,
            endedAt: endedAt ?? self.endedAt,
            interrupted: interrupted ?? self.interrupted
        )
    }
}

/// The element VoiceOver focused last, from a `Will set element:` line.
public struct VoiceOverCursor: Sendable, Equatable {
    public let label: String?
    public let frame: CGRect
    public let bundleID: String?
    public let time: Date

    public init(label: String?, frame: CGRect, bundleID: String?, time: Date) {
        self.label = label
        self.frame = frame
        self.bundleID = bundleID
        self.time = time
    }
}

/// One app announcement (`UIAccessibility.post(.announcement)`), apart from element speech: its own mark and ring.
public struct VoiceOverAnnouncement: Sendable, Equatable {
    public let text: String
    public let time: Date
    public let mark: UInt64
    /// The posting app's process id and name, as the `vot` log gave them (the simulator's note has no name).
    public let pid: UInt32?
    public let processName: String?

    public init(text: String, time: Date, mark: UInt64, pid: UInt32?, processName: String?) {
        self.text = text
        self.time = time
        self.mark = mark
        self.pid = pid
        self.processName = processName
    }
}

/// One message of the `vot` process log with the time the system logged it.
public struct VoiceOverLogEntry: Sendable, Equatable {
    public let message: String
    public let time: Date

    public init(message: String, time: Date) {
        self.message = message
        self.time = time
    }
}

/// Reads what VoiceOver said, as the shared journal keeps it: the seam the receipt wait and the providers use.
public protocol VoiceOverSpeechReading: Sendable {
    /// The phrases with a mark above `mark` (all kept ones for `nil`) and the mark to read from next.
    func speech(since mark: UInt64?) async -> (phrases: [VoiceOverPhrase], next: UInt64)
}

/// What VoiceOver says, its cursor and the announcements apps post, journaled from the log of the `vot` process.
/// The physical iPhone (`os_trace_relay`) and the iOS Simulator (`simctl spawn … log stream`) emit the same lines, so
/// both feed this one journal and the product reads them identically. Nothing polls: the
/// source pushes entries into `ingest(_:)` and subscribers of `changes()` are woken.
///
/// `mark` increases by 1 per phrase starting at 1; `speech(since:)` returns phrases with a mark above `since` (all
/// kept ones for `nil`) and `next` is the largest mark issued (what to pass as `since` to read only what is new).
/// Announcements have their own marks and ring. Origin comes from the order of the log: a pending announcement note
/// (FIFO) makes the next speech an announcement; else a cursor line since the previous speech makes it an element;
/// else it is system.
public actor VoiceOverLogJournal: VoiceOverSpeechReading {
    public static let phraseLimit = 512
    public static let announcementLimit = 256
    /// Unrecognized marker lines, before any recognized one, that make the format unknown.
    public static let unrecognizedLimit = 20
    /// How long an unknown format refuses `start()` before the next use tries a new stream.
    public static let formatRetryInterval: TimeInterval = 60
    /// How far apart a speech request and a cursor line may be logged to be the same focus move. VoiceOver logs them
    /// in either order: ≤ 10 ms apart in 271 of 296 key commands measured on an iPad (iOS 26), speech first or cursor
    /// first; a touch sets the cursor ~530 ms before it speaks (iOS Simulator 27.2, it waits for the finger). So a
    /// cursor waits up to `cursorFirstWindow` for its speech, and a speech only `speechFirstWindow` for its cursor.
    /// Speech with no cursor nearby is the reader's own (rotor, hints, alerts).
    public static let cursorFirstWindow: TimeInterval = 1
    public static let speechFirstWindow: TimeInterval = 0.05
    /// How long an app's announcement note waits for its speech (it comes ~20 ms later); a note VoiceOver dropped
    /// never labels later speech.
    public static let announcementWindow: TimeInterval = 2

    private static let logger = TrailLogger(.ios, "voiceover-journal")

    private let source: String
    private let signals = IOSSignalBroadcast()

    private var phrases: [VoiceOverPhrase] = []
    private var lastMark: UInt64 = 0
    /// The highest mark readers see. A speech request whose origin waits on a cursor line (`unpairedSpeech`) is held
    /// above it, so no reader gets a phrase whose origin changes afterwards.
    private var publishedMark: UInt64 = 0
    private var announcementItems: [VoiceOverAnnouncement] = []
    private var lastAnnouncementMark: UInt64 = 0
    private var requestCounter: UInt64 = 0
    /// The times of announcement notes not yet matched to a speech request (FIFO: a note comes ~20 ms before its
    /// speech).
    private var pendingNotes: [Date] = []
    /// The time of the last cursor line no speech request took yet.
    private var unpairedCursor: Date?
    /// The last speech request with no cursor yet, held from readers until a cursor line logged within
    /// `speechFirstWindow` makes it an element's or the window passes (`system`).
    private var unpairedSpeech: (request: UInt64, time: Date)?
    /// Requests the voice has not begun yet, oldest first. The speech queue replaces: when it begins,
    /// it says the newest, and the older ones were dropped.
    private var waitingRequests: [UInt64] = []
    /// The request the voice is saying, until it completes or is stopped, and the speech queue's id for it.
    private var speakingRequest: UInt64?
    private var speakingUtterance: String?
    /// The one-shot deadline that publishes a held request when no later line comes to settle it.
    private var settleTask: Task<Void, Never>?
    private var cursorValue: VoiceOverCursor?
    private var recognizedAny = false
    private var unrecognizedCount = 0
    private var formatUnknownFlag = false
    private var formatUnknownSince: Date?
    private var finished = false

    /// `source` names where the lines come from (a device id), only for the debug log.
    public init(source: String) {
        self.source = source
    }

    /// Lines carry the VoiceOver markers but none matched what the parser knows: the log's format changed. The
    /// journal stops reading; the source should stop its stream.
    /// It holds for `formatRetryInterval`; the first use after that judges the format again on a new stream (VoiceOver
    /// may have been restarted or updated), so a burst of odd lines never disables the reader for the whole Session.
    public var isFormatUnknown: Bool {
        guard formatUnknownFlag else { return false }
        if let since = formatUnknownSince, Date().timeIntervalSince(since) >= Self.formatRetryInterval {
            formatUnknownFlag = false
            formatUnknownSince = nil
            recognizedAny = false
            unrecognizedCount = 0
            return false
        }
        return true
    }

    // MARK: Reading

    public func speech(since mark: UInt64?) -> (phrases: [VoiceOverPhrase], next: UInt64) {
        let after = mark ?? 0
        let published = phrases.filter { $0.mark <= publishedMark }
        let selected = mark.map { since in published.filter { $0.mark > since } } ?? published
        return (selected, max(after, publishedMark))
    }

    /// The announcements apps posted after `mark` (all kept ones for `nil`) and the mark to read from next; the same
    /// meaning as `speech(since:)`, with its own marks.
    public func announcements(since mark: UInt64?) -> (items: [VoiceOverAnnouncement], next: UInt64) {
        let after = mark ?? 0
        let selected = mark.map { since in announcementItems.filter { $0.mark > since } } ?? announcementItems
        return (selected, max(after, lastAnnouncementMark))
    }

    /// The last element VoiceOver focused since the source opened; `nil` when none was seen.
    public func cursor() -> VoiceOverCursor? { cursorValue }

    /// One signal per entry batch that changed something (phrases, an announcement or a cursor), and when the source
    /// ended (`sourceEnded()`). Finishes on `finish()`.
    public func changes() -> AsyncStream<Void> { signals.subscribe() }

    // MARK: Feeding

    /// Journals a batch of log entries, in order; one signal at the end when something changed.
    public func ingest(_ entries: [VoiceOverLogEntry]) {
        guard !finished else { return }
        var changed = false
        for entry in entries {
            guard !formatUnknownFlag else { break }
            if apply(entry) { changed = true }
        }
        if phrases.count > Self.phraseLimit { phrases.removeFirst(phrases.count - Self.phraseLimit) }
        if announcementItems.count > Self.announcementLimit {
            announcementItems.removeFirst(announcementItems.count - Self.announcementLimit)
        }
        if changed { signals.signal() }
    }

    /// The source's stream ended (VoiceOver went off, the stream failed, or its format was unknown): what was held is
    /// published, pending notes and cursors are dropped (a new `vot` starts over), and subscribers wake so a receipt wait or an observer reads again and reopens.
    public func sourceEnded() {
        guard !finished else { return }
        publishHeld()
        pendingNotes.removeAll()
        unpairedCursor = nil
        waitingRequests.removeAll()
        speakingRequest = nil
        speakingUtterance = nil
        signals.signal()
    }

    /// Ends every `changes()` stream and refuses later entries.
    public func finish() {
        finished = true
        settleTask?.cancel()
        settleTask = nil
        signals.finish()
    }

    /// Publishes a held request as it stands (its cursor did not come in time). Internal for tests, which settle
    /// without waiting for the deadline.
    func publishHeld() {
        unpairedSpeech = nil
        settleTask?.cancel()
        settleTask = nil
        publishedMark = lastMark
    }

    /// Called by the deadline: the held request is the reader's own unless a cursor took it meanwhile.
    private func settle(request: UInt64) {
        guard !finished, unpairedSpeech?.request == request else { return }
        publishHeld()
        signals.signal()
    }

    private func holdForCursor(request: UInt64, time: Date) {
        unpairedSpeech = (request, time)
        settleTask?.cancel()
        let wait = Duration.milliseconds(Int64(Self.speechFirstWindow * 1_000))
        settleTask = Task { [weak self] in
            do {
                try await Task.sleep(for: wait)
            } catch {
                return
            }
            await self?.settle(request: request)
        }
    }

    private func markElement(request: UInt64) {
        for index in phrases.indices.reversed() {
            let phrase = phrases[index]
            guard phrase.request == request else {
                if phrase.request < request { break }
                continue
            }
            phrases[index] = phrase.with(origin: .element)
        }
    }

    /// Applies `change` to every phrase of `request` still in the ring.
    private func updatePhrases(of request: UInt64, _ change: (VoiceOverPhrase) -> VoiceOverPhrase) {
        for index in phrases.indices.reversed() {
            let phrase = phrases[index]
            guard phrase.request == request else {
                if phrase.request < request { break }
                continue
            }
            phrases[index] = change(phrase)
        }
    }

    /// The voice began the newest waiting request; the older waiting ones were dropped unsaid.
    private func voiceStarted(_ utterance: String?, at time: Date) -> Bool {
        guard let request = waitingRequests.popLast() else { return false }
        // A voice still speaking with no stop logged: the new one cut it.
        if let speaking = speakingRequest {
            updatePhrases(of: speaking) { $0.with(endedAt: time, interrupted: true) }
        }
        for dropped in waitingRequests {
            updatePhrases(of: dropped) { $0.with(interrupted: true) }
        }
        waitingRequests.removeAll()
        speakingRequest = request
        speakingUtterance = utterance
        updatePhrases(of: request) { $0.with(startedAt: time) }
        return true
    }

    /// The voice said `utterance` to its end. One already stopped, or that another replaced, is not the
    /// one being said any more.
    private func voiceCompleted(_ utterance: String, at time: Date) -> Bool {
        guard utterance == speakingUtterance else { return false }
        return voiceStopped(at: time, cut: false)
    }

    private func voiceStopped(at time: Date, cut: Bool) -> Bool {
        guard let request = speakingRequest else { return false }
        speakingRequest = nil
        speakingUtterance = nil
        updatePhrases(of: request) { $0.with(endedAt: time, interrupted: cut) }
        return true
    }

    private func apply(_ entry: VoiceOverLogEntry) -> Bool {
        let time = entry.time
        let line = VoiceOverLogLine.parse(entry.message)
        // A held request is settled by any later line logged past its window, or by the next speech or note.
        if let held = unpairedSpeech {
            let late = time.timeIntervalSince(held.time) > Self.speechFirstWindow
            var next = false
            if case .speech = line { next = true }
            if case .announcement = line { next = true }
            if late || next { publishHeld() }
        }
        switch line {
        case nil:
            return false
        case .speech(let parts):
            recognizedAny = true
            requestCounter += 1
            let origin: VoiceOverOrigin
            pendingNotes.removeAll { time.timeIntervalSince($0) > Self.announcementWindow }
            var held = false
            if !pendingNotes.isEmpty {
                pendingNotes.removeFirst()
                // An announcement is never the speech a pending cursor waits for.
                unpairedCursor = nil
                origin = .announcement
            } else if let cursorTime = unpairedCursor, abs(time.timeIntervalSince(cursorTime)) <= Self.cursorFirstWindow {
                origin = .element
                unpairedCursor = nil
            } else {
                origin = .system
                held = true
            }
            if !parts.isEmpty { waitingRequests.append(requestCounter) }
            for part in parts {
                lastMark += 1
                phrases.append(VoiceOverPhrase(
                    text: part, time: time, mark: lastMark, request: requestCounter, origin: origin
                ))
            }
            if held {
                holdForCursor(request: requestCounter, time: time)
            } else {
                publishedMark = lastMark
            }
            return true
        case .announcement(let announcement):
            recognizedAny = true
            lastAnnouncementMark += 1
            pendingNotes.append(time)
            announcementItems.append(VoiceOverAnnouncement(
                text: announcement.text, time: time, mark: lastAnnouncementMark,
                pid: announcement.pid, processName: announcement.processName
            ))
            return true
        case .cursor(let cursor):
            recognizedAny = true
            if let speech = unpairedSpeech, abs(time.timeIntervalSince(speech.time)) <= Self.speechFirstWindow {
                // The speech came first: it was this element's.
                unpairedCursor = nil
                markElement(request: speech.request)
                publishHeld()
            } else {
                unpairedCursor = time
            }
            cursorValue = VoiceOverCursor(label: cursor.label, frame: cursor.frame, bundleID: cursor.bundleID, time: time)
            return true
        // The speech queue's lines time the requests; they never vouch for the log's format, which only
        // the request, cursor and note lines do.
        case .speechStarted(let utterance):
            return voiceStarted(utterance, at: time)
        case .speechCompleted(let utterance):
            return voiceCompleted(utterance, at: time)
        case .speechStopped(let cut):
            return voiceStopped(at: time, cut: cut)
        case .unrecognized(let marker):
            Self.logger.debug(
                "VoiceOver log line not recognized",
                ["source": .id(source), "marker": .private(marker)]
            )
            guard !recognizedAny else { return false }
            unrecognizedCount += 1
            if unrecognizedCount >= Self.unrecognizedLimit {
                formatUnknownFlag = true
                formatUnknownSince = Date()
                Self.logger.debug(
                    "VoiceOver log format unknown: only unrecognized lines; the journal stays empty",
                    ["source": .id(source), "count": .public(unrecognizedCount)]
                )
            }
            return false
        }
    }
}
